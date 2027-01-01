// SPDX-License-Identifier: MIT

//! One language server (#46), spoken to over its stdin and stdout with
//! JSON-RPC 2.0 (`framing.zig`): `initialize`, documents kept in sync
//! (`didOpen`, incremental `didChange`, `didSave`), requests (definition,
//! hover) matched to their replies by id, the server's own requests
//! answered, and what it publishes (diagnostics) handed to the caller
//! (`Heard`), for `Servers.zig` to apply.
//! https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/
//!
//! Never blocks: both pipes are nonblocking; the caller reads when the
//! server's stdout is readable (`readable`) and writes while output waits
//! (`wantsWrite`, `writable`), through zui's `Sources`. Everything the
//! server sends is untrusted: a stream that can't be framed, a body that
//! isn't a JSON-RPC object, or output it stops reading (`max_out`) kills
//! it (`state` `.dead`): never the editor. A write to a server that went
//! away (EPIPE) is a death too, with SIGPIPE ignored.
// The pipes are `pipes.zig`'s ends (#670): Linux fds, or on Windows a
// child of zui's `Sources` (`pipes.spawnChild`), or a test's in memory.
// ponytail: Linux spawns and reaps with its own fds and wait4; zui's
// `Sources.spawn` there too would be one way for both: a story of its
// own. No timeout for `initialize`
// or requests: a server that never answers is only killed once its
// unread input passes `max_out`.

const Client = @This();
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const framing = @import("framing.zig");
const position = @import("position.zig");
pub const pipes = @import("pipes.zig");
/// One end of a server's pipe (#670).
pub const End = pipes.End;
const Buffer = @import("../Buffer.zig");
const Rope = Buffer.Rope;

const log = std.log.scoped(.lsp);

pub const State = enum { starting, ready, dead };

/// How the server wants documents synced.
pub const Sync = enum { none, full, incremental };

/// What the server said it does (`initialize`'s reply).
pub const Capabilities = struct {
    sync: Sync = .none,
    open_close: bool = false,
    save: bool = false,
    definition: bool = false,
    hover: bool = false,
    completion: bool = false,
    /// `textDocument/references` (#261).
    references: bool = false,
    /// `textDocument/rename`, and `prepareRename` before it.
    rename: bool = false,
    prepare_rename: bool = false,
    /// `textDocument/codeAction`, and `codeAction/resolve` for actions
    /// it sends without their edits.
    code_action: bool = false,
    code_action_resolve: bool = false,
    /// #262: signature help, symbols, inlay hints, formatting.
    signature: bool = false,
    document_symbol: bool = false,
    workspace_symbol: bool = false,
    inlay_hint: bool = false,
    /// `textDocument/codeLens` (#570), and `codeLens/resolve`.
    code_lens: bool = false,
    code_lens_resolve: bool = false,
    /// `diagnosticProvider` (#652): diagnostics pulled.
    diagnostic: bool = false,
    /// Its `identifier`, sent back with each ask (printable, at most 64).
    diagnostic_id_buf: [64]u8 = undefined,
    diagnostic_id_len: u8 = 0,
    formatting: bool = false,
    range_formatting: bool = false,
    encoding: position.Encoding = .utf16,
    trigger_buf: [16]u8 = undefined,
    trigger_len: u8 = 0,
    /// The characters that ask for signature help (and those that ask
    /// again while it shows), one byte each.
    sig_buf: [16]u8 = undefined,
    sig_len: u8 = 0,

    /// The characters that ask for signature help.
    pub fn signatureTriggers(c: *const Capabilities) []const u8 {
        return c.sig_buf[0..c.sig_len];
    }

    /// The characters that ask for completion, one byte each: ASCII
    /// punctuation only (a longer trigger, "::", by its last character).
    pub fn triggers(c: *const Capabilities) []const u8 {
        return c.trigger_buf[0..c.trigger_len];
    }
};

/// A started server's ends: its stdin, stdout, its stderr when piped
/// (#361: `spawnWith` `.pipe`; `.none` when it's swala's), its process.
pub const Pipes = pipes.Pipes;

/// At most this much of a server's stderr waits to be taken (`errors`);
/// past it, what comes is dropped until it's taken.
pub const max_errors = 64 << 10;
/// The most `readErrors` reads in one call (#379 review): a server
/// writing stderr without pause can't hold a frame.
pub const max_err_read = 128 << 10;

pub const LaunchError = error{ OutOfMemory, NotFound, Failed, NotThere };

/// Starts a server: a real process (`spawn`), or the tests' pipes.
pub const Launch = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, argv: []const []const u8, tool: ?*Tool) LaunchError!Pipes,
    /// How the program is chosen and run (#151); its `ran` set.
    tool: ?*Tool = null,
};

pub const Tool = @import("../tool_path.zig").Tool;

pub const Range = struct { start: position.Position, end: position.Position };

/// A diagnostic as published, its text in the caller's arena.
pub const Diagnostic = struct {
    range: Range,
    /// 1 error, 2 warning, 3 information, 4 hint.
    severity: u3 = 1,
    message: []const u8 = "",
    source: []const u8 = "",
};

/// What came in, in the caller's arena.
pub const Heard = union(enum) {
    /// `initialize` answered and `initialized` sent: documents may open.
    ready,
    diagnostics: struct { uri: []const u8, version: ?i64, items: []const Diagnostic },
    /// A definition request's reply; `uri` null when there is none.
    definition: Definition,
    /// A hover request's reply as plain text ("" for none), and the
    /// range it's about, if it says.
    /// `plain`: the server said it's plain text (#379 review), shown as
    /// written; else Markdown.
    hover: struct { id: u64, text: []const u8, range: ?Range = null, plain: bool = false },
    /// A completion request's reply (none for an error).
    completion: struct { id: u64, incomplete: bool = false, items: []const CompletionItem = &.{} },
    /// A references request's reply: none for an error (`refused`).
    references: struct { id: u64, places: []const Location = &.{}, refused: ?[]const u8 = null },
    /// `prepareRename`'s reply: the range to rename and its text, or
    /// neither (the server leaves it to the client: the word there);
    /// `refused` when it can't be renamed (the server's words, or "").
    prepare_rename: struct { id: u64, range: ?Range = null, placeholder: ?[]const u8 = null, refused: ?[]const u8 = null },
    /// A rename's reply: its edit, or why not.
    rename: struct { id: u64, edit: ?WorkspaceEdit = null, refused: ?[]const u8 = null },
    /// A code action request's reply.
    code_actions: struct { id: u64, actions: []const Action = &.{}, refused: ?[]const u8 = null },
    /// `codeAction/resolve`'s reply: the action filled in.
    resolved: struct { id: u64, action: ?Action = null, refused: ?[]const u8 = null },
    /// `workspace/executeCommand` failed.
    executed: struct { id: u64, refused: ?[]const u8 = null },
    /// The server asks for an edit (`workspace/applyEdit`): answer it
    /// with `answerApplyEdit` and its `id`, in this `poll`.
    apply_edit: struct { id: std.json.Value, edit: WorkspaceEdit },
    /// Signature help (#262): the active signature's label ("" for
    /// none), the active parameter's bytes in it, its documentation.
    signature: struct { id: u64, label: []const u8 = "", bold: ?[2]usize = null, doc: []const u8 = "" },
    /// A document's symbols, flattened in order, children after their
    /// parent one deeper.
    symbols: Symbols,
    /// The workspace's symbols matching a query.
    workspace_symbols: Symbols,
    inlay_hints: struct { id: u64, hints: []const InlayHint = &.{} },
    /// A document's code lenses (#570).
    code_lens: struct { id: u64, lenses: []const CodeLens = &.{} },
    /// `codeLens/resolve`'s reply: the lens filled in (null: refused).
    code_lens_resolved: struct { id: u64, lens: ?CodeLens = null },
    /// `workspace/codeLens/refresh`: ask the lenses again (answered).
    code_lens_refresh,
    /// A `textDocument/diagnostic` reply (#652).
    pulled: Pulled,
    /// `workspace/diagnostic/refresh`: ask the open files' diagnostics
    /// again (answered).
    diagnostic_refresh,
    /// A formatting reply: its edits (null when refused: `refused`).
    formatted: struct { id: u64, edits: ?[]const TextEdit = null, refused: ?[]const u8 = null },
    /// `$/progress` (work done progress): a server's long task.
    progress: Progress,
    /// A schema's content asked for (#505, `vscode/content`, only from a
    /// `schemas` server): answer with `answerContent` or `refuseContent`
    /// and its `id` (copy it: it's in the poll's arena).
    content: struct { id: std.json.Value, uri: []const u8 },
};

/// A pulled diagnostic report (#652): `full` with its items, else
/// unchanged since `previousResultId`; `refused` an error (`retrigger`:
/// the server asks to be asked again).
pub const Pulled = struct {
    id: u64,
    full: bool = false,
    result_id: ?[]const u8 = null,
    items: []const Diagnostic = &.{},
    /// Other files' reports, when the server sends them.
    related: []const Related = &.{},
    refused: bool = false,
    retrigger: bool = false,

    pub const Related = struct { uri: []const u8, full: bool = false, result_id: ?[]const u8 = null, items: []const Diagnostic = &.{} };
};

/// A `textDocument/documentSymbol` or `workspace/symbol` reply: the
/// request's `id` and its symbols (in the reply's arena).
pub const Symbols = struct {
    id: u64,
    list: []const Symbol = &.{},
    /// The server answered with an error (#556 review): none listed, not
    /// a list that's empty.
    failed: bool = false,
};

/// A symbol a reply names: in a document (`uri` empty) or a workspace.
pub const Symbol = struct {
    name: []const u8,
    /// A document symbol's detail, a workspace symbol's container.
    detail: []const u8 = "",
    /// LSP's SymbolKind (1 file … 26 type parameter); 0 none.
    kind: u8 = 0,
    range: Range,
    /// The name's range (`selectionRange`), else `range`.
    selection: Range,
    /// How deep it nests (0 at the top).
    depth: u8 = 0,
    uri: []const u8 = "",
};

/// A code lens (#570): its line, its command's title (empty while it
/// isn't resolved), the command and the lens as JSON text ("" none).
pub const CodeLens = struct { line: u32, title: []const u8, command: []const u8, raw: []const u8 };

/// Most code lenses read from one reply.
pub const max_code_lenses = 10_000;

/// An inlay hint: its text at a position (labels joined).
pub const InlayHint = struct { at: position.Position, label: []const u8 };

/// A `$/progress` notification: one step of the server task `token`
/// names (its type kept: `i:7`, `s:7`), in the message's arena.
pub const Progress = struct {
    token: []const u8,
    kind: enum { begin, report, end },
    title: []const u8 = "",
    message: []const u8 = "",
    percentage: ?u8 = null,
};

/// Most symbols read from one reply.
pub const max_symbols = 10_000;
/// Deepest nesting of document symbols read.
pub const max_symbol_depth = 16;
/// Most inlay hints read from one reply.
pub const max_inlay_hints = 10_000;

/// A place in a file a reply names.
pub const Location = struct { uri: []const u8, range: Range };

/// Edits to one file, as a `WorkspaceEdit` names them; `version` the
/// document's as the server had it (null: whatever it is).
pub const FileEdit = struct { uri: []const u8, version: ?i64 = null, edits: []const TextEdit };

/// A `WorkspaceEdit`: `changes` or `documentChanges`, read alike.
pub const WorkspaceEdit = struct {
    files: []const FileEdit = &.{},
    /// It creates, renames or deletes files (not done), or names more
    /// than swala reads: not applied at all.
    unsupported: bool = false,
};

/// A code action, or a bare command, as offered.
pub const Action = struct {
    title: []const u8,
    edit: ?WorkspaceEdit = null,
    /// The `Command` to run after the edit (`{command, arguments}`).
    command: ?std.json.Value = null,
    /// Why it can't be chosen now (`disabled.reason`), or null.
    disabled: ?[]const u8 = null,
    preferred: bool = false,
    /// What came in, sent back to `codeAction/resolve`.
    raw: std.json.Value,
};

/// Most places read from a references reply.
pub const max_locations = 10_000;
/// Most files one workspace edit changes.
pub const max_edit_files = 1000;
/// Most text edits one workspace edit makes, over all its files.
pub const max_text_edits = 100_000;
/// Most code actions read from one reply.
pub const max_actions = 256;

/// A text edit a reply names.
pub const TextEdit = struct { range: Range, text: []const u8 };

/// A completion a server offers, as swala uses it.
pub const CompletionItem = struct {
    label: []const u8,
    /// LSP's CompletionItemKind (1 text … 25 type parameter); 0 none.
    kind: u8 = 0,
    detail: []const u8 = "",
    /// Its documentation as text.
    doc: []const u8 = "",
    /// What typing is matched against (`filterText`, else the label).
    filter: []const u8,
    /// Its place among the others (`sortText`, else the label).
    sort: []const u8,
    /// What goes in: `textEdit`'s text, else `insertText`, else the label.
    text: []const u8,
    /// `text` is a snippet (`$1`, `${1:x}`).
    snippet: bool = false,
    /// What it replaces (`textEdit`'s range, or an insert-replace edit's
    /// insert range); null: the word typed.
    range: ?Range = null,
    /// Edits made with it elsewhere (an import).
    extra: []const TextEdit = &.{},
};

/// Most completion items read from one reply.
pub const max_completion_items = 5000;
/// Most extra edits read from one item.
pub const max_extra_edits = 64;

/// Asks for completion at `at` (synced first: `didChange`); `trigger`, the
/// character typed that asked, else asked for (Ctrl+Space or typing).
pub fn askCompletion(c: *Client, doc: *const Doc, at: usize, trigger: ?u8) error{OutOfMemory}!?u64 {
    if (c.state != .ready or !c.caps.completion or c.pending.count() >= max_pending) return null;
    const mirror = &(doc.mirror orelse return null);
    const id = c.next_id;
    const where = .{ .uri = doc.uri };
    const pos = position.of(mirror, at, c.caps.encoding);
    if (trigger) |t|
        try c.request(.completion, .{ .textDocument = where, .position = pos, .context = .{ .triggerKind = 2, .triggerCharacter = &[_]u8{t} } })
    else
        try c.request(.completion, .{ .textDocument = where, .position = pos, .context = .{ .triggerKind = 1 } });
    return c.taken(id);
}

fn completionOf(arena: std.mem.Allocator, id: u64, result: std.json.Value) error{OutOfMemory}!@FieldType(Heard, "completion") {
    const list, const incomplete = switch (result) {
        .array => |a| .{ a.items, false },
        .object => .{
            if (get(result, "items")) |i| (if (i == .array) i.array.items else &.{}) else &.{},
            if (get(result, "isIncomplete")) |x| x == .bool and x.bool else false,
        },
        else => .{ &[_]std.json.Value{}, false },
    };
    var items: std.ArrayList(CompletionItem) = .empty;
    for (list[0..@min(list.len, max_completion_items)]) |v| if (try itemOf(arena, v)) |it| try items.append(arena, it);
    return .{ .id = id, .incomplete = incomplete, .items = items.items };
}

/// A string field cut to `max` bytes at a character; null when it isn't one.
/// `key`'s string when it's at most `max` bytes, else null (never cut:
/// an id cut would name something else).
fn wholeString(v: std.json.Value, key: []const u8, max: usize) ?[]const u8 {
    const x = get(v, key) orelse return null;
    return if (x == .string and x.string.len <= max) x.string else null;
}

fn stringOf(v: std.json.Value, key: []const u8, max: usize) ?[]const u8 {
    const x = get(v, key) orelse return null;
    if (x != .string) return null;
    var n = @min(x.string.len, max);
    while (n > 0 and n < x.string.len and x.string[n] & 0xC0 == 0x80) n -= 1;
    return x.string[0..n];
}

fn itemOf(arena: std.mem.Allocator, v: std.json.Value) error{OutOfMemory}!?CompletionItem {
    const label = stringOf(v, "label", 256) orelse return null;
    if (label.len == 0) return null;
    var it: CompletionItem = .{ .label = label, .filter = stringOf(v, "filterText", 256) orelse label, .sort = stringOf(v, "sortText", 256) orelse label, .text = stringOf(v, "insertText", 4096) orelse label };
    if (get(v, "kind")) |k| if (k == .integer and k.integer >= 1 and k.integer <= 25) {
        it.kind = @intCast(k.integer);
    };
    it.detail = stringOf(v, "detail", 256) orelse "";
    if (get(v, "documentation")) |d| it.doc = try hoverText(arena, d);
    if (get(v, "insertTextFormat")) |f| it.snippet = f == .integer and f.integer == 2;
    if (get(v, "textEdit")) |te| {
        // A TextEdit, or an InsertReplaceEdit (its insert range).
        const range = get(te, "range") orelse get(te, "insert") orelse return null;
        it.range = rangeOf(range) orelse return null;
        it.text = stringOf(te, "newText", 4096) orelse return null;
    }
    if (get(v, "additionalTextEdits")) |list| if (list == .array) {
        var extra: std.ArrayList(TextEdit) = .empty;
        for (list.array.items[0..@min(list.array.items.len, max_extra_edits)]) |e| {
            const r = rangeOf(get(e, "range") orelse return null) orelse return null;
            try extra.append(arena, .{ .range = r, .text = stringOf(e, "newText", 4096) orelse return null });
        }
        it.extra = extra.items;
    };
    return it;
}

/// Where a definition is: the first place a reply names.
pub const Definition = struct {
    id: u64,
    uri: ?[]const u8 = null,
    range: Range = .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 0, .character = 0 } },
};

/// A document as the server has it.
pub const Doc = struct {
    /// Owned.
    uri: []u8,
    /// The LSP language id; borrowed.
    language: []const u8,
    version: i64 = 0,
    /// The text the server has: positions sent and read are in it.
    mirror: ?Rope = null,
    /// The buffer's log length `mirror` is at.
    sent: usize = 0,
    /// Pulled diagnostics (#652): the ask waiting, the `version` it (or
    /// the last) was for (-1: ask again), the last report's `resultId`
    /// (owned).
    pull_id: ?u64 = null,
    pulled: i64 = -1,
    pull_result: ?[]u8 = null,

    pub fn deinit(d: *Doc, gpa: std.mem.Allocator) void {
        gpa.free(d.uri);
        if (d.pull_result) |p| gpa.free(p);
        if (d.mirror) |*m| m.deinit();
        d.* = undefined;
    }
};

pub const Method = enum { definition, hover };
const Kind = enum { initialize, definition, hover, completion, references, prepare_rename, rename, code_action, resolve, execute, signature, document_symbol, workspace_symbol, inlay_hint, code_lens, code_lens_resolve, formatting, range_formatting, diagnostic, shutdown };

/// Output waiting past this: the server stopped reading, it's hung.
pub const max_out = 64 << 20;
/// A `$/progress` token kept, at most, with its type's two bytes.
pub const max_token = 128;
/// Edits since the last sync past this go as one full text.
pub const max_ops_per_change = 256;
/// Most diagnostics kept from one publish (decorations' own limit).
pub const max_diagnostics = 10_000;
/// Longest hover text, in bytes (cut at a character).
pub const max_hover = 64 << 10;
/// Most requests waiting for a reply.
pub const max_pending = 1024;
/// Most bytes read in one `readable`: a server that never stops
/// writing still lets frames be drawn.
pub const max_read = 4 << 20;

gpa: std.mem.Allocator,
state: State = .dead,
pid: ?linux.pid_t = null,
/// Its process as a child of zui's `Sources` (Windows), else null.
child: ?Pipes.Proc = null,
/// Counts its starts: which run of the server an answer is for (a pid
/// is null on Windows and in tests).
serial: u32 = 0,
to: End = .none,
from: End = .none,
reader: framing.Reader = .{},
out: std.ArrayList(u8) = .empty,
/// Bytes of `out` already written.
written: usize = 0,
next_id: u64 = 1,
pending: std.AutoHashMapUnmanaged(u64, Kind) = .empty,
caps: Capabilities = .{},
/// The server's `serverInfo` from `initialize` (#317): "name version",
/// cut at its length; empty when it gave none.
server_info_buf: [96]u8 = undefined,
server_info_len: usize = 0,
/// typescript-language-server's `$/typescriptVersion` (#537): the
/// tsserver it runs and where it found it; empty until it says.
ts_version_buf: [max_ts_version]u8 = undefined,
ts_version_len: usize = 0,
ts_source: TsSource = .none,
/// `max_out`; less in tests.
out_limit: usize = max_out,
/// Its stderr's read end when piped (#361), else `.none`.
err: End = .none,
/// What it wrote to stderr, not yet taken (`readErrors`; the owner
/// takes and clears it).
errors: std.ArrayList(u8) = .empty,
/// The settings it's given (#268), answering `workspace/configuration`;
/// owned.
configuration: ?std.json.Parsed(std.json.Value) = null,
/// A server taking swala's JSON schemas (#505, `plugin.Server.json_schemas`):
/// its settings pushed once ready (VS Code's JSON server reads them only
/// from didChangeConfiguration), `vscode/content` heard as `content`.
schemas: bool = false,

pub fn init(gpa: std.mem.Allocator) Client {
    return .{ .gpa = gpa };
}

/// Reads what the server wrote to its stderr, when piped, into `errors`
/// (at most `max_errors` waiting), to where it would block or
/// `max_err_read` was read; at its end the pipe is closed. Never fails: what can't be kept is dropped.
pub fn readErrors(c: *Client) void {
    readErrorsFrom(c.gpa, &c.err, &c.errors);
}

/// `readErrors` for any client (#325: a debug adapter's): what `end`
/// holds into `errors`, `end` closed and `.none` at its end.
pub fn readErrorsFrom(gpa: std.mem.Allocator, end: *End, errors: *std.ArrayList(u8)) void {
    if (!end.isOpen()) return;
    var buf: [16 << 10]u8 = undefined;
    var total: usize = 0;
    while (total < max_err_read) {
        const rc = end.read(buf[0..@min(buf.len, max_err_read - total)]) catch |e| switch (e) {
            error.WouldBlock => return,
            error.Failed => 0,
        };
        if (rc == 0) {
            end.close();
            return;
        }
        total += rc;
        const room = max_errors -| errors.items.len;
        errors.appendSlice(gpa, buf[0..@min(rc, room)]) catch {};
    }
}

/// Starts the server and sends `initialize` for the folder `root_uri`.
/// The state is `.starting` until it answers (`Heard.ready`); on an
/// error, `.dead`.
/// Starts the server `argv` for the project at `root_uri`, sending
/// `init_options` (its settings) as `initializationOptions` when given.
pub fn start(c: *Client, launch: Launch, argv: []const []const u8, root_uri: []const u8, init_options: ?std.json.Value) (LaunchError || error{OutOfMemory})!void {
    std.debug.assert(c.state == .dead);
    ignoreSigpipe();
    const p = try launch.call(launch.ctx, argv, launch.tool);
    c.state = .starting;
    c.serial +%= 1;
    c.pid = p.pid;
    c.child = p.child;
    c.to = p.to_server;
    c.from = p.from_server;
    c.err.close();
    c.err = p.errors;
    c.reader.buf.clearRetainingCapacity();
    c.reader.taken = 0;
    c.out.clearRetainingCapacity();
    c.written = 0;
    c.pending.clearRetainingCapacity();
    c.caps = .{};
    const name = std.fs.path.basename(root_uri);
    const pid: ?i64 = switch (builtin.os.tag) {
        .linux => linux.getpid(),
        .windows => std.os.windows.GetCurrentProcessId(),
        else => null,
    };
    const folders = &[_]struct { uri: []const u8, name: []const u8 }{.{ .uri = root_uri, .name = name }};
    const offered = .{
        .general = .{ .positionEncodings = &[_][]const u8{ "utf-8", "utf-16" } },
        .textDocument = .{
            .synchronization = .{ .didSave = true },
            .hover = .{ .contentFormat = &[_][]const u8{ "plaintext", "markdown" } },
            .completion = .{ .contextSupport = true, .completionItem = .{ .snippetSupport = true, .documentationFormat = &[_][]const u8{ "plaintext", "markdown" } } },
            .definition = .{ .linkSupport = true },
            .publishDiagnostics = .{ .versionSupport = true },
            .diagnostic = .{ .dynamicRegistration = false, .relatedDocumentSupport = true },
            .references = struct {}{},
            .signatureHelp = .{ .contextSupport = true, .signatureInformation = .{ .documentationFormat = &[_][]const u8{ "plaintext", "markdown" }, .parameterInformation = .{ .labelOffsetSupport = true }, .activeParameterSupport = true } },
            .documentSymbol = .{ .hierarchicalDocumentSymbolSupport = true },
            .inlayHint = struct {}{},
            .codeLens = struct {}{},
            .formatting = struct {}{},
            .rangeFormatting = struct {}{},
            .rename = .{ .prepareSupport = true },
            .codeAction = .{
                .codeActionLiteralSupport = .{ .codeActionKind = .{ .valueSet = &[_][]const u8{ "", "quickfix", "refactor", "refactor.extract", "refactor.inline", "refactor.rewrite", "source", "source.organizeImports", "source.fixAll" } } },
                .isPreferredSupport = true,
                .disabledSupport = true,
                .dataSupport = true,
                .resolveSupport = .{ .properties = &[_][]const u8{"edit"} },
            },
        },
        .workspace = .{ .configuration = true, .workspaceFolders = true, .applyEdit = true, .workspaceEdit = .{ .documentChanges = true }, .executeCommand = struct {}{}, .codeLens = .{ .refreshSupport = true }, .diagnostics = .{ .refreshSupport = true }, .symbol = struct {}{}, .didChangeWatchedFiles = .{ .dynamicRegistration = false } },
        .window = .{ .workDoneProgress = true },
    };
    // Two literals: `initializationOptions` left out, not null, without any.
    const sent = if (init_options) |o| c.request(.initialize, .{
        .processId = pid,
        .clientInfo = .{ .name = "swala" },
        .rootUri = root_uri,
        .workspaceFolders = folders,
        .capabilities = offered,
        .initializationOptions = o,
    }) else c.request(.initialize, .{
        .processId = pid,
        .clientInfo = .{ .name = "swala" },
        .rootUri = root_uri,
        .workspaceFolders = folders,
        .capabilities = offered,
    });
    sent catch |e| {
        c.kill();
        return e;
    };
}

/// Frees everything; the server is killed if it still runs (`shutdown`
/// asks it to go first).
pub fn deinit(c: *Client) void {
    c.kill();
    c.errors.deinit(c.gpa);
    c.reader.deinit(c.gpa);
    c.out.deinit(c.gpa);
    c.pending.deinit(c.gpa);
    if (c.configuration) |*p| p.deinit();
    c.* = undefined;
}

/// The settings the server is given (#268), copied: what
/// `workspace/configuration` is answered from; a running server is told
/// with `workspace/didChangeConfiguration`.
pub fn configure(c: *Client, settings: ?std.json.Value) error{OutOfMemory}!void {
    // The new copy made first: out of memory keeps the old.
    var next: ?std.json.Parsed(std.json.Value) = null;
    if (settings) |v| {
        const text = try std.json.Stringify.valueAlloc(c.gpa, v, .{});
        defer c.gpa.free(text);
        // The writer's own output reads back, but for numbers JSON can't
        // say (an infinity written as such): then none.
        next = std.json.parseFromSlice(std.json.Value, c.gpa, text, .{}) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => blk: {
                log.warn("settings for the server not JSON: {t}; none given", .{e});
                break :blk null;
            },
        };
    }
    if (c.configuration) |*p| p.deinit();
    c.configuration = next;
    if (c.state == .ready) try c.notify("workspace/didChangeConfiguration", .{ .settings = if (c.configuration) |p| p.value else .null });
}

/// The settings under `section` (dotted: `python.analysis`); all of them
/// for none; null when they don't have it.
fn sectionOf(c: *const Client, section: ?[]const u8) std.json.Value {
    var v = if (c.configuration) |p| p.value else return .null;
    const name = section orelse return v;
    var it = std.mem.splitScalar(u8, name, '.');
    while (it.next()) |part| {
        if (v != .object) return .null;
        v = v.object.get(part) orelse return .null;
    }
    return v;
}

/// Whether output waits to be written: watch the server's stdin.
pub fn wantsWrite(c: *const Client) bool {
    return c.state != .dead and c.written < c.out.items.len;
}

/// Reads what the server wrote, to where it would block (at most
/// `max_read`), and adds what it means to `out` (in `arena`). End of
/// file, a read error or a stream that can't be trusted: `.dead`.
pub fn readable(c: *Client, arena: std.mem.Allocator, out: *std.ArrayList(Heard)) error{OutOfMemory}!void {
    if (c.state == .dead) return;
    var buf: [64 << 10]u8 = undefined;
    var total: usize = 0;
    while (total < max_read) {
        const rc = c.from.read(&buf) catch |e| switch (e) {
            error.WouldBlock => break,
            error.Failed => {
                log.info("server's output: {t}; stopped", .{e});
                return c.kill();
            },
        };
        if (rc == 0) {
            log.info("server closed its output; stopped", .{});
            return c.kill();
        }
        total += rc;
        try c.take(arena, buf[0..rc], out);
        if (c.state == .dead) return;
    }
}

/// `bytes` as read from the server: framed, each message handled.
pub fn take(c: *Client, arena: std.mem.Allocator, bytes: []const u8, out: *std.ArrayList(Heard)) error{OutOfMemory}!void {
    c.reader.feed(c.gpa, bytes) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.warn("server sent a message too big ({t}); stopped", .{e});
            return c.kill();
        },
    };
    while (c.state != .dead) {
        const body = (c.reader.next() catch |e| {
            log.warn("server sent what isn't a message ({t}); stopped", .{e});
            return c.kill();
        }) orelse break;
        try c.handle(arena, body, out);
    }
}

/// Writes what waits, to where it would block. A server gone (EPIPE),
/// or one not reading while `max_out` waits: `.dead`.
pub fn writable(c: *Client) void {
    while (c.state != .dead and c.written < c.out.items.len) {
        const left = c.out.items[c.written..];
        c.written += c.to.write(left) catch |e| switch (e) {
            error.WouldBlock => break,
            error.Broken, error.Failed => {
                log.info("server's input: {t}; stopped", .{e});
                return c.kill();
            },
        };
    }
    if (c.written == c.out.items.len) {
        c.out.clearRetainingCapacity();
        c.written = 0;
    } else if (c.written >= 64 << 10 and c.written >= c.out.items.len / 2) {
        // A server that never quite catches up: what it took let go of,
        // so what's kept is what waits (#684 review).
        const left = c.out.items.len - c.written;
        std.mem.copyForwards(u8, c.out.items[0..left], c.out.items[c.written..]);
        c.out.shrinkRetainingCapacity(left);
        c.written = 0;
    }
    if (c.out.items.len - c.written > c.out_limit) {
        log.warn("server stopped reading ({d} bytes waiting); stopped", .{c.out.items.len - c.written});
        c.kill();
    }
}

/// Opens `doc` on the server with `b`'s text, as version 1. Only once
/// the server is ready.
pub fn didOpen(c: *Client, doc: *Doc, b: *const Buffer) error{OutOfMemory}!void {
    std.debug.assert(c.state == .ready and doc.mirror == null);
    var mirror = b.snapshot();
    errdefer mirror.deinit();
    if (c.caps.open_close) {
        const text = try textOf(c.gpa, &mirror);
        defer c.gpa.free(text);
        try c.notify("textDocument/didOpen", .{ .textDocument = .{ .uri = doc.uri, .languageId = doc.language, .version = 1, .text = text } });
    }
    doc.mirror = mirror;
    doc.version = 1;
    doc.sent = b.log.items.len;
}

/// Sends `b`'s edits since `doc` was last synced: each op as an
/// incremental change, positions in the text before it; one full text
/// when the server syncs whole documents or past `max_ops_per_change`.
/// Out of memory: nothing sent, the doc as it was. An edit that splits
/// or completes a character (a byte at a time, from `--remote`) sends
/// the whole text: the server's U+FFFD for each half would leave its
/// copy apart from ours.
pub fn didChange(c: *Client, doc: *Doc, b: *const Buffer) error{OutOfMemory}!void {
    if (c.state != .ready) return;
    const old = &(doc.mirror orelse return);
    const ops = b.log.items[@min(doc.sent, b.log.items.len)..];
    if (ops.len == 0) return;
    if (!c.caps.open_close or c.caps.sync == .none) {
        // The server reads files itself: only positions follow.
        const now = b.snapshot();
        old.deinit();
        doc.mirror = now;
        doc.sent = b.log.items.len;
        return;
    }
    var mirror: Rope = undefined;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(c.gpa);
    if (c.caps.sync == .full or ops.len > max_ops_per_change or !try whole(old, ops)) {
        mirror = b.snapshot();
        errdefer mirror.deinit();
        const text = try textOf(c.gpa, &mirror);
        defer c.gpa.free(text);
        try c.encode(&body, .{ .jsonrpc = "2.0", .method = "textDocument/didChange", .params = .{
            .textDocument = .{ .uri = doc.uri, .version = doc.version + 1 },
            .contentChanges = &[_]struct { text: []const u8 }{.{ .text = text }},
        } });
    } else {
        const Change = struct { range: Range, text: []const u8 };
        const changes = try c.gpa.alloc(Change, ops.len);
        defer c.gpa.free(changes);
        var texts: std.heap.ArenaAllocator = .init(c.gpa);
        defer texts.deinit();
        mirror = old.clone();
        errdefer mirror.deinit();
        for (ops, changes) |op, *ch| {
            ch.* = .{
                .range = .{ .start = position.of(&mirror, op.at, c.caps.encoding), .end = position.of(&mirror, op.at + op.removed.len, c.caps.encoding) },
                .text = try sanitize(texts.allocator(), op.inserted),
            };
            const next = try mirror.replace(op.at, op.at + op.removed.len, op.inserted);
            mirror.deinit();
            mirror = next;
        }
        try c.encode(&body, .{ .jsonrpc = "2.0", .method = "textDocument/didChange", .params = .{
            .textDocument = .{ .uri = doc.uri, .version = doc.version + 1 },
            .contentChanges = changes,
        } });
    }
    c.queue(body.items) catch |e| {
        mirror.deinit();
        return e;
    };
    old.deinit();
    doc.mirror = mirror;
    doc.version += 1;
    doc.sent = b.log.items.len;
}

/// Says `doc` was saved, if the server asked to hear it.
pub fn didSave(c: *Client, doc: *const Doc) error{OutOfMemory}!void {
    if (c.state != .ready or !c.caps.save or doc.mirror == null) return;
    try c.notify("textDocument/didSave", .{ .textDocument = .{ .uri = doc.uri } });
}

/// Says `doc` was closed.
pub fn didClose(c: *Client, doc: *const Doc) error{OutOfMemory}!void {
    if (c.state != .ready or !c.caps.open_close or doc.mirror == null) return;
    try c.notify("textDocument/didClose", .{ .textDocument = .{ .uri = doc.uri } });
}

/// Asks for `method` at `at` in `doc`'s text as last synced (sync it
/// first: `didChange`): the request's id, its reply heard later; null
/// when the server can't (not ready, not offered, too many waiting).
pub fn ask(c: *Client, method: Method, doc: *const Doc, at: usize) error{OutOfMemory}!?u64 {
    if (c.state != .ready or c.pending.count() >= max_pending) return null;
    const mirror = &(doc.mirror orelse return null);
    const offered = switch (method) {
        .definition => c.caps.definition,
        .hover => c.caps.hover,
    };
    if (!offered) return null;
    const id = c.next_id;
    try c.request(switch (method) {
        .definition => .definition,
        .hover => .hover,
    }, .{ .textDocument = .{ .uri = doc.uri }, .position = position.of(mirror, at, c.caps.encoding) });
    return c.taken(id);
}

/// Asks where what is at `at` is used, its declaration included
/// (#261); null when the server can't.
pub fn askReferences(c: *Client, doc: *const Doc, at: usize) error{OutOfMemory}!?u64 {
    if (!c.can(c.caps.references)) return null;
    const mirror = &(doc.mirror orelse return null);
    const id = c.next_id;
    try c.request(.references, .{ .textDocument = .{ .uri = doc.uri }, .position = position.of(mirror, at, c.caps.encoding), .context = .{ .includeDeclaration = true } });
    return c.taken(id);
}

/// Asks whether what is at `at` can be renamed, and its range; null
/// when the server doesn't say before (`rename` alone: the word there).
pub fn askPrepareRename(c: *Client, doc: *const Doc, at: usize) error{OutOfMemory}!?u64 {
    if (!c.can(c.caps.rename and c.caps.prepare_rename)) return null;
    const mirror = &(doc.mirror orelse return null);
    const id = c.next_id;
    try c.request(.prepare_rename, .{ .textDocument = .{ .uri = doc.uri }, .position = position.of(mirror, at, c.caps.encoding) });
    return c.taken(id);
}

/// Asks for the edit renaming what is at `at` to `name`.
pub fn askRename(c: *Client, doc: *const Doc, at: usize, name: []const u8) error{OutOfMemory}!?u64 {
    if (!c.can(c.caps.rename)) return null;
    const mirror = &(doc.mirror orelse return null);
    const id = c.next_id;
    try c.request(.rename, .{ .textDocument = .{ .uri = doc.uri }, .position = position.of(mirror, at, c.caps.encoding), .newName = name });
    return c.taken(id);
}

/// Asks for the code actions over `from`..`to`, with the server's own
/// diagnostics there as context.
pub fn askCodeActions(c: *Client, doc: *const Doc, from: usize, to: usize, diagnostics: []const Diagnostic) error{OutOfMemory}!?u64 {
    if (!c.can(c.caps.code_action)) return null;
    const mirror = &(doc.mirror orelse return null);
    const id = c.next_id;
    const Out = struct { range: Range, severity: u3, message: []const u8, source: ?[]const u8 };
    var list: std.ArrayList(Out) = .empty;
    defer list.deinit(c.gpa);
    for (diagnostics) |d| try list.append(c.gpa, .{ .range = d.range, .severity = d.severity, .message = d.message, .source = if (d.source.len > 0) d.source else null });
    try c.request(.code_action, .{
        .textDocument = .{ .uri = doc.uri },
        .range = Range{ .start = position.of(mirror, from, c.caps.encoding), .end = position.of(mirror, to, c.caps.encoding) },
        .context = .{ .diagnostics = list.items, .triggerKind = 1 },
    });
    return c.taken(id);
}

/// Asks the server to fill in `action`'s edit (`codeAction/resolve`);
/// null when it doesn't resolve.
pub fn resolveAction(c: *Client, action: *const Action) error{OutOfMemory}!?u64 {
    if (!c.can(c.caps.code_action_resolve)) return null;
    const id = c.next_id;
    try c.request(.resolve, action.raw);
    return c.taken(id);
}

/// Runs `command` (`{command, arguments}`) on the server
/// (`workspace/executeCommand`); its edits come as `apply_edit`.
pub fn executeCommand(c: *Client, command: std.json.Value) error{OutOfMemory}!?u64 {
    if (!c.can(true)) return null;
    const name = get(command, "command") orelse return null;
    if (name != .string) return null;
    const id = c.next_id;
    if (get(command, "arguments")) |args|
        try c.request(.execute, .{ .command = name.string, .arguments = args })
    else
        try c.request(.execute, .{ .command = name.string });
    return c.taken(id);
}

/// A schema URI's longest, in bytes (#505).
pub const max_uri = 4096;

/// Answers a `content` request (#505) with the schema's text.
pub fn answerContent(c: *Client, id: std.json.Value, text: []const u8) error{OutOfMemory}!void {
    try c.reply(id, text);
}

/// Refuses a `content` request (#505), saying why: the server shows it
/// at the file's `$schema`.
pub fn refuseContent(c: *Client, id: std.json.Value, why: []const u8) error{OutOfMemory}!void {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(c.gpa);
    // -32803: LSP's RequestFailed.
    try c.encode(&body, .{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = -32803, .message = why } });
    try c.queue(body.items);
}

/// Tells the server a schema's content changed (#505, `json/schemaContent`):
/// it asks again.
pub fn schemaChanged(c: *Client, uri: []const u8) error{OutOfMemory}!void {
    try c.notify("json/schemaContent", &[_][]const u8{uri});
}

/// Answers the server's `workspace/applyEdit` `id`: whether it was
/// applied, and why not.
pub fn answerApplyEdit(c: *Client, id: std.json.Value, applied: bool, reason: ?[]const u8) error{OutOfMemory}!void {
    if (reason) |r| try c.reply(id, .{ .applied = applied, .failureReason = r }) else try c.reply(id, .{ .applied = applied });
}

/// Asks for signature help at `at` (#262): `trigger`, the character
/// typed that asked, else asked for; `again` while one shows.
pub fn askSignature(c: *Client, doc: *const Doc, at: usize, trigger: ?u8, again: bool) error{OutOfMemory}!?u64 {
    if (!c.can(c.caps.signature)) return null;
    const mirror = &(doc.mirror orelse return null);
    const id = c.next_id;
    const where = .{ .uri = doc.uri };
    const pos = position.of(mirror, at, c.caps.encoding);
    if (trigger) |t|
        try c.request(.signature, .{ .textDocument = where, .position = pos, .context = .{ .triggerKind = 2, .triggerCharacter = &[_]u8{t}, .isRetrigger = again } })
    else
        try c.request(.signature, .{ .textDocument = where, .position = pos, .context = .{ .triggerKind = if (again) @as(u8, 3) else 1, .isRetrigger = again } });
    return c.taken(id);
}

/// Asks for `doc`'s symbols.
pub fn askSymbols(c: *Client, doc: *const Doc) error{OutOfMemory}!?u64 {
    if (!c.can(c.caps.document_symbol)) return null;
    const id = c.next_id;
    try c.request(.document_symbol, .{ .textDocument = .{ .uri = doc.uri } });
    return c.taken(id);
}

/// Asks for the workspace's symbols matching `query`.
pub fn askWorkspaceSymbols(c: *Client, query: []const u8) error{OutOfMemory}!?u64 {
    if (!c.can(c.caps.workspace_symbol)) return null;
    const id = c.next_id;
    try c.request(.workspace_symbol, .{ .query = query });
    return c.taken(id);
}

/// Asks for the inlay hints over `from`..`to` in `doc`.
pub fn askInlayHints(c: *Client, doc: *const Doc, from: usize, to: usize) error{OutOfMemory}!?u64 {
    if (!c.can(c.caps.inlay_hint)) return null;
    const mirror = &(doc.mirror orelse return null);
    const id = c.next_id;
    try c.request(.inlay_hint, .{ .textDocument = .{ .uri = doc.uri }, .range = Range{ .start = position.of(mirror, from, c.caps.encoding), .end = position.of(mirror, to, c.caps.encoding) } });
    return c.taken(id);
}

/// Asks for `doc`'s diagnostics (#652).
/// `previous`: the last report's `resultId`, for an `unchanged` answer.
pub fn askDiagnostics(c: *Client, doc: *const Doc, previous: ?[]const u8) error{OutOfMemory}!?u64 {
    if (!c.can(c.caps.diagnostic)) return null;
    const id = c.next_id;
    // Optional fields left out, not null.
    var arena: std.heap.ArenaAllocator = .init(c.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var td: std.json.ObjectMap = .empty;
    try td.put(a, "uri", .{ .string = doc.uri });
    var params: std.json.ObjectMap = .empty;
    try params.put(a, "textDocument", .{ .object = td });
    if (c.caps.diagnostic_id_len > 0) try params.put(a, "identifier", .{ .string = c.caps.diagnostic_id_buf[0..c.caps.diagnostic_id_len] });
    if (previous) |p| try params.put(a, "previousResultId", .{ .string = p });
    try c.request(.diagnostic, std.json.Value{ .object = params });
    return c.taken(id);
}

/// Most related documents read from one pulled report.
pub const max_related = 64;

/// A result id kept, at most (longer: not kept, the next ask is whole).
pub const max_result_id = 256;

/// A `DocumentDiagnosticReport` read: hostile shapes left out.
fn pulledOf(arena: std.mem.Allocator, id: u64, result: std.json.Value) error{OutOfMemory}!Pulled {
    const one = try reportOf(arena, result);
    var out: Pulled = .{ .id = id, .full = one.full, .result_id = one.result_id, .items = one.items };
    if (get(result, "relatedDocuments")) |rel| if (rel == .object) {
        const list = try arena.alloc(Pulled.Related, @min(rel.object.count(), max_related));
        var n: usize = 0;
        var it = rel.object.iterator();
        while (it.next()) |kv| {
            if (n == list.len) break;
            if (kv.value_ptr.* != .object or get(kv.value_ptr.*, "kind") == null) continue;
            const r = try reportOf(arena, kv.value_ptr.*);
            list[n] = .{ .uri = kv.key_ptr.*, .full = r.full, .result_id = r.result_id, .items = r.items };
            n += 1;
        }
        out.related = list[0..n];
    };
    return out;
}

/// One report: `full` with `items`, else unchanged; its `resultId`.
fn reportOf(arena: std.mem.Allocator, v: std.json.Value) error{OutOfMemory}!Pulled.Related {
    const kind = wholeString(v, "kind", 16) orelse "";
    const rid = wholeString(v, "resultId", max_result_id);
    if (!std.mem.eql(u8, kind, "full")) return .{ .uri = "", .result_id = rid };
    const list = get(v, "items") orelse std.json.Value.null;
    return .{ .uri = "", .full = true, .result_id = rid, .items = if (list == .array) try diagnosticsOf(arena, list.array.items) else &.{} };
}

/// Diagnostics read, at most `max_diagnostics`; one without a range
/// left out.
fn diagnosticsOf(arena: std.mem.Allocator, list: []const std.json.Value) error{OutOfMemory}![]const Diagnostic {
    const items = try arena.alloc(Diagnostic, @min(list.len, max_diagnostics));
    var n: usize = 0;
    for (list[0..items.len]) |d| {
        const range = rangeOf(get(d, "range") orelse continue) orelse continue;
        const sev = get(d, "severity");
        const message = get(d, "message");
        const source = get(d, "source");
        items[n] = .{
            .range = range,
            .severity = if (sev != null and sev.? == .integer and sev.?.integer >= 1 and sev.?.integer <= 4) @intCast(sev.?.integer) else 1,
            .message = if (message != null and message.? == .string) message.?.string else "",
            .source = if (source != null and source.? == .string) source.?.string else "",
        };
        n += 1;
    }
    return items[0..n];
}

/// Asks for `doc`'s code lenses (#570).
pub fn askCodeLens(c: *Client, doc: *const Doc) error{OutOfMemory}!?u64 {
    if (!c.can(c.caps.code_lens)) return null;
    const id = c.next_id;
    try c.request(.code_lens, .{ .textDocument = .{ .uri = doc.uri } });
    return c.taken(id);
}

/// Sends a lens back to be filled in (`raw`: the lens as JSON text).
pub fn resolveCodeLens(c: *Client, raw: []const u8) error{OutOfMemory}!?u64 {
    if (!c.can(c.caps.code_lens_resolve) or raw.len == 0) return null;
    var arena: std.heap.ArenaAllocator = .init(c.gpa);
    defer arena.deinit();
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), raw, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null, // ours, as read: never
    };
    const id = c.next_id;
    try c.request(.code_lens_resolve, v);
    return c.taken(id);
}

/// Asks for the edits formatting `doc` (`range`: only that part, when
/// the server formats ranges).
pub fn askFormatting(c: *Client, doc: *const Doc, range: ?[2]usize, tab_size: u32, spaces: bool) error{OutOfMemory}!?u64 {
    const mirror = &(doc.mirror orelse return null);
    const options = .{ .tabSize = tab_size, .insertSpaces = spaces, .trimTrailingWhitespace = true, .insertFinalNewline = true };
    const id = c.next_id;
    if (range) |r| {
        if (!c.can(c.caps.range_formatting)) return null;
        try c.request(.range_formatting, .{ .textDocument = .{ .uri = doc.uri }, .range = Range{ .start = position.of(mirror, r[0], c.caps.encoding), .end = position.of(mirror, r[1], c.caps.encoding) }, .options = options });
    } else {
        if (!c.can(c.caps.formatting)) return null;
        try c.request(.formatting, .{ .textDocument = .{ .uri = doc.uri }, .options = options });
    }
    return c.taken(id);
}

/// A file the server may watch changed: `kind` 1 created, 2 changed,
/// 3 deleted (`workspace/didChangeWatchedFiles`).
pub const FileEvent = struct { uri: []const u8, type: u8 };

/// Tells the server of files changed outside it.
pub fn didChangeWatchedFiles(c: *Client, changes: []const FileEvent) error{OutOfMemory}!void {
    if (c.state != .ready or changes.len == 0) return;
    try c.notify("workspace/didChangeWatchedFiles", .{ .changes = changes });
}

/// Bytes written to the client's side and not yet taken by the server.
pub fn unwritten(c: *const Client) usize {
    return c.out.items.len - c.written;
}

/// Ready, offering it, and room for another request.
fn can(c: *const Client, offered: bool) bool {
    return c.state == .ready and offered and c.pending.count() < max_pending;
}

/// Gives up on request `id`: its reply is dropped, and the server told.
pub fn cancel(c: *Client, id: u64) error{OutOfMemory}!void {
    if (!c.pending.remove(id) or c.state == .dead) return;
    try c.notify("$/cancelRequest", .{ .id = id });
}

/// Asks the server to go (`shutdown`, `exit`), waits for it at most
/// `wait_ms`, then kills it. Blocks: for quitting only.
pub fn shutdown(c: *Client, wait_ms: u32) void {
    if (c.state == .ready) {
        c.request(.shutdown, null) catch {};
        c.notify("exit", null) catch {};
        c.writable();
    }
    c.to.close();
    if (c.pid != null) {
        var p: Pipes = .{ .to_server = .none, .from_server = .none, .pid = c.pid };
        var waited: u32 = 0;
        while (waited < wait_ms) : (waited += 10) {
            if (p.exited()) {
                c.pid = null;
                break;
            }
            var ts: linux.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
            _ = linux.nanosleep(&ts, null);
        }
    }
    c.kill();
}

/// Ends the server now: pipes closed, the process killed and reaped.
pub fn kill(c: *Client) void {
    // Its last words (a crash's) are read before its stderr closes.
    c.readErrors();
    var p: Pipes = .{ .to_server = c.to, .from_server = c.from, .errors = c.err, .pid = c.pid, .child = c.child };
    p.end();
    c.to = .none;
    c.from = .none;
    c.err = .none;
    c.pid = null;
    c.child = null;
    c.state = .dead;
    c.pending.clearRetainingCapacity();
    c.out.clearRetainingCapacity();
    c.written = 0;
}

// --- what comes in

fn handle(c: *Client, arena: std.mem.Allocator, body: []const u8, out: *std.ArrayList(Heard)) error{OutOfMemory}!void {
    const msg = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{ .duplicate_field_behavior = .use_last }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.warn("server sent what isn't JSON; stopped", .{});
            return c.kill();
        },
    };
    const version = get(msg, "jsonrpc");
    if (msg != .object or version == null or version.? != .string or !std.mem.eql(u8, version.?.string, "2.0")) {
        log.warn("server sent what isn't JSON-RPC 2.0; stopped", .{});
        return c.kill();
    }
    const method = get(msg, "method");
    const id = get(msg, "id");
    if (method) |m| {
        if (m != .string) return; // nothing to answer to
        if (id) |i| if (std.mem.eql(u8, m.string, "workspace/codeLens/refresh")) {
            if (i != .integer and i != .string) return;
            try c.reply(i, null);
            return out.append(arena, .code_lens_refresh);
        } else if (std.mem.eql(u8, m.string, "workspace/diagnostic/refresh")) {
            if (i != .integer and i != .string) return;
            try c.reply(i, null);
            return out.append(arena, .diagnostic_refresh);
        } else if (std.mem.eql(u8, m.string, "workspace/applyEdit")) {
            if (i != .integer and i != .string) return;
            const edit = get(get(msg, "params") orelse .null, "edit") orelse .null;
            return out.append(arena, .{ .apply_edit = .{ .id = i, .edit = try workspaceEditOf(arena, edit) } });
        } else if (c.schemas and std.mem.eql(u8, m.string, "vscode/content")) {
            if (i != .integer and i != .string) return;
            // One string, by position (`["uri"]`) or alone.
            const p = get(msg, "params") orelse .null;
            const u = if (p == .array and p.array.items.len == 1) p.array.items[0] else p;
            if (u != .string or u.string.len == 0 or u.string.len > max_uri or !printable(u.string)) {
                var bad: std.ArrayList(u8) = .empty;
                defer bad.deinit(c.gpa);
                try c.encode(&bad, .{ .jsonrpc = "2.0", .id = i, .@"error" = .{ .code = -32602, .message = "not a schema's URI" } });
                return c.queue(bad.items);
            }
            return out.append(arena, .{ .content = .{ .id = i, .uri = u.string } });
        } else return c.answer(m.string, i, get(msg, "params"));
        return c.notified(arena, m.string, get(msg, "params"), out);
    }
    // A reply: to one of ours (an integer id we sent), else ignored.
    const i = id orelse return;
    if (i != .integer or i.integer < 1) return;
    const kind = c.pending.fetchRemove(@intCast(i.integer)) orelse return;
    if (get(msg, "error")) |err| {
        const text = get(err, "message");
        log.info("server: {t} failed: {s}", .{ kind.value, if (text != null and text.? == .string) text.?.string else "" });
        if (kind.value == .initialize) return c.kill();
        // An answer all the same: the request is over. The server's
        // words, for the ones said in the window.
        const why = try sanitize(arena, if (text != null and text.? == .string) text.?.string[0..@min(text.?.string.len, 512)] else "");
        const k = kind.key;
        switch (kind.value) {
            .definition => try out.append(arena, .{ .definition = .{ .id = k } }),
            .hover => try out.append(arena, .{ .hover = .{ .id = k, .text = "" } }),
            .completion => try out.append(arena, .{ .completion = .{ .id = k } }),
            .references => try out.append(arena, .{ .references = .{ .id = k, .refused = why } }),
            .prepare_rename => try out.append(arena, .{ .prepare_rename = .{ .id = k, .refused = why } }),
            .rename => try out.append(arena, .{ .rename = .{ .id = k, .refused = why } }),
            .code_action => try out.append(arena, .{ .code_actions = .{ .id = k, .refused = why } }),
            .resolve => try out.append(arena, .{ .resolved = .{ .id = k, .refused = why } }),
            .execute => try out.append(arena, .{ .executed = .{ .id = k, .refused = why } }),
            .signature => try out.append(arena, .{ .signature = .{ .id = k } }),
            .document_symbol => try out.append(arena, .{ .symbols = .{ .id = k, .failed = true } }),
            .workspace_symbol => try out.append(arena, .{ .workspace_symbols = .{ .id = k, .failed = true } }),
            .inlay_hint => try out.append(arena, .{ .inlay_hints = .{ .id = k } }),
            .code_lens => try out.append(arena, .{ .code_lens = .{ .id = k } }),
            .code_lens_resolve => try out.append(arena, .{ .code_lens_resolved = .{ .id = k } }),
            .formatting, .range_formatting => try out.append(arena, .{ .formatted = .{ .id = k, .refused = why } }),
            .diagnostic => {
                const rt = get(get(err, "data") orelse .null, "retriggerRequest");
                try out.append(arena, .{ .pulled = .{ .id = k, .refused = true, .retrigger = rt != null and rt.? == .bool and rt.?.bool } });
            },
            .initialize, .shutdown => {},
        }
        return;
    }
    const result = get(msg, "result") orelse std.json.Value.null;
    switch (kind.value) {
        .initialize => {
            c.caps = capabilities(get(result, "capabilities") orelse .null, get(result, "positionEncoding") orelse
                get(get(result, "capabilities") orelse .null, "positionEncoding") orelse .null);
            c.server_info_len = 0;
            c.ts_version_len = 0;
            const si = get(result, "serverInfo") orelse .null;
            if (get(si, "name")) |n| if (n == .string and n.string.len > 0) {
                var w: std.Io.Writer = .fixed(&c.server_info_buf);
                const v = get(si, "version") orelse .null;
                if (v == .string and v.string.len > 0) w.print("{s} {s}", .{ n.string, v.string }) catch {} else w.writeAll(n.string) catch {};
                // Whole characters, one line: a server's text is untrusted.
                c.server_info_len = lineOf(w.buffered());
            };
            try c.notify("initialized", struct {}{});
            if (c.schemas) if (c.configuration) |p| try c.notify("workspace/didChangeConfiguration", .{ .settings = p.value });
            c.state = .ready;
            try out.append(arena, .ready);
        },
        .definition => try out.append(arena, .{ .definition = definitionOf(kind.key, result) }),
        .hover => try out.append(arena, .{ .hover = .{
            .id = kind.key,
            .text = try hoverText(arena, get(result, "contents") orelse .null),
            .plain = plainKind(get(result, "contents") orelse .null),
            .range = if (get(result, "range")) |r| rangeOf(r) else null,
        } }),
        .completion => try out.append(arena, .{ .completion = try completionOf(arena, kind.key, result) }),
        .references => try out.append(arena, .{ .references = .{ .id = kind.key, .places = try locationsOf(arena, result) } }),
        .prepare_rename => try out.append(arena, .{ .prepare_rename = prepareOf(kind.key, result) }),
        .rename => try out.append(arena, .{ .rename = if (result == .null)
            .{ .id = kind.key, .refused = "" }
        else
            .{ .id = kind.key, .edit = try workspaceEditOf(arena, result) } }),
        .code_action => try out.append(arena, .{ .code_actions = .{ .id = kind.key, .actions = try actionsOf(arena, result) } }),
        .resolve => try out.append(arena, .{ .resolved = .{ .id = kind.key, .action = try actionOf(arena, result) } }),
        .signature => try out.append(arena, .{ .signature = try signatureOf(arena, kind.key, result) }),
        .document_symbol => try out.append(arena, .{ .symbols = .{ .id = kind.key, .list = try symbolsOf(arena, result) } }),
        .workspace_symbol => try out.append(arena, .{ .workspace_symbols = .{ .id = kind.key, .list = try symbolsOf(arena, result) } }),
        .inlay_hint => try out.append(arena, .{ .inlay_hints = .{ .id = kind.key, .hints = try inlayHintsOf(arena, result) } }),
        .code_lens => try out.append(arena, .{ .code_lens = .{ .id = kind.key, .lenses = try lensesOf(arena, result) } }),
        .code_lens_resolve => try out.append(arena, .{ .code_lens_resolved = .{ .id = kind.key, .lens = try lensOf(arena, result) } }),
        .formatting, .range_formatting => {
            var total: usize = 0;
            const edits = if (result == .null) &[_]TextEdit{} else try textEditsOf(arena, result, &total);
            try out.append(arena, .{ .formatted = if (edits) |e| .{ .id = kind.key, .edits = e } else .{ .id = kind.key, .refused = "" } });
        },
        .diagnostic => try out.append(arena, .{ .pulled = try pulledOf(arena, kind.key, result) }),
        .execute, .shutdown => {},
    }
}

/// The most `workspace/configuration` items answered (a null each);
/// past it, an error.
pub const max_config_items = 1024;

/// Answers a request from the server.
fn answer(c: *Client, method: []const u8, id: std.json.Value, params: ?std.json.Value) error{OutOfMemory}!void {
    if (id != .integer and id != .string) return; // not an id: can't be answered
    if (std.mem.eql(u8, method, "workspace/configuration")) {
        // Each item's section of the settings (#268), null where they
        // have none (the server's defaults).
        const items = get(params orelse .null, "items");
        const n = if (items != null and items.? == .array) items.?.array.items.len else 0;
        if (n <= max_config_items) {
            var out: [max_config_items]std.json.Value = undefined;
            for (out[0..n], 0..) |*o, k| {
                const sec = get(items.?.array.items[k], "section");
                o.* = c.sectionOf(if (sec != null and sec.? == .string) sec.?.string else null);
            }
            return c.reply(id, out[0..n]);
        }
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(c.gpa);
        try c.encode(&body, .{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = -32602, .message = "too many items" } });
        return c.queue(body.items);
    }
    if (std.mem.eql(u8, method, "client/registerCapability") or std.mem.eql(u8, method, "client/unregisterCapability") or
        std.mem.eql(u8, method, "window/workDoneProgress/create"))
        return c.reply(id, null);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(c.gpa);
    try c.encode(&body, .{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = -32601, .message = "not supported" } });
    try c.queue(body.items);
}

fn notified(c: *Client, arena: std.mem.Allocator, method: []const u8, params: ?std.json.Value, out: *std.ArrayList(Heard)) error{OutOfMemory}!void {
    const p = params orelse return;
    if (std.mem.eql(u8, method, "$/typescriptVersion")) {
        // Whole characters, one line: a server's text is untrusted.
        const v = stringOf(p, "version", max_ts_version) orelse "";
        c.ts_version_len = lineOf(v);
        @memcpy(c.ts_version_buf[0..c.ts_version_len], v[0..c.ts_version_len]);
        const src = stringOf(p, "source", 16) orelse "";
        c.ts_source = std.meta.stringToEnum(TsSource, src) orelse if (std.mem.eql(u8, src, "user-setting")) .user_setting else .none;
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/publishDiagnostics")) {
        const uri = get(p, "uri") orelse return;
        if (uri != .string) return;
        const version: ?i64 = if (get(p, "version")) |v| (if (v == .integer) v.integer else null) else null;
        const list = get(p, "diagnostics") orelse return;
        if (list != .array) return;
        return out.append(arena, .{ .diagnostics = .{ .uri = uri.string, .version = version, .items = try diagnosticsOf(arena, list.array.items) } });
    }
    if (std.mem.eql(u8, method, "$/progress")) {
        const tok = get(p, "token") orelse return;
        // Its type kept (7 and "7" are two tokens); one too long to keep
        // whole left out, never cut to a prefix another shares.
        const token = switch (tok) {
            .string => |t| if (t.len <= max_token - 2) try std.fmt.allocPrint(arena, "s:{s}", .{t}) else return,
            .integer => |n| try std.fmt.allocPrint(arena, "i:{d}", .{n}),
            else => return,
        };
        const v = get(p, "value") orelse return;
        const k = stringOf(v, "kind", 16) orelse return;
        const kind = std.meta.stringToEnum(@FieldType(Progress, "kind"), k) orelse return;
        const pct = get(v, "percentage");
        return out.append(arena, .{ .progress = .{
            .token = token,
            .kind = kind,
            .title = try sanitize(arena, stringOf(v, "title", 128) orelse ""),
            .message = try sanitize(arena, stringOf(v, "message", 256) orelse ""),
            .percentage = if (pct != null and pct.? == .integer and pct.?.integer >= 0 and pct.?.integer <= 100) @intCast(pct.?.integer) else null,
        } });
    }
    if (std.mem.eql(u8, method, "window/logMessage") or std.mem.eql(u8, method, "window/showMessage")) {
        const m = get(p, "message") orelse return;
        const t = get(p, "type");
        const serious = t != null and t.? == .integer and t.?.integer <= 2;
        const text = if (m == .string) m.string[0..@min(m.string.len, 1024)] else "";
        if (serious) log.info("server: {s}", .{text}) else log.debug("server: {s}", .{text});
    }
}

/// Longest `$/typescriptVersion` version kept.
pub const max_ts_version = 32;

/// Where typescript-language-server found its tsserver.
pub const TsSource = enum { none, workspace, user_setting, bundled };

/// The tsserver's version and source, once the server said (#537).
pub fn typescriptVersion(c: *const Client) ?struct { []const u8, TsSource } {
    if (c.ts_version_len == 0) return null;
    return .{ c.ts_version_buf[0..c.ts_version_len], c.ts_source };
}

/// What the server said it is, "zls 0.15.0"; empty when it didn't.
pub fn serverInfo(c: *const Client) []const u8 {
    return c.server_info_buf[0..c.server_info_len];
}

/// How much of `text` is whole UTF-8 characters before any control
/// character.
/// Printable ASCII only (#505: a URI, which escapes the rest).
fn printable(text: []const u8) bool {
    for (text) |b| if (b < 0x21 or b > 0x7e) return false;
    return true;
}

fn lineOf(text: []const u8) usize {
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch break;
        if (i + len > text.len or text[i] < 0x20 or text[i] == 0x7f) break;
        _ = std.unicode.utf8Decode(text[i .. i + len]) catch break;
        i += len;
    }
    return i;
}

fn capabilities(caps: std.json.Value, encoding: std.json.Value) Capabilities {
    var out: Capabilities = .{};
    if (get(caps, "textDocumentSync")) |s| switch (s) {
        .integer => |k| {
            out.sync = syncKind(k);
            out.open_close = out.sync != .none;
        },
        .object => {
            if (get(s, "change")) |k| if (k == .integer) {
                out.sync = syncKind(k.integer);
            };
            if (get(s, "openClose")) |o| out.open_close = o == .bool and o.bool;
            if (get(s, "save")) |v| out.save = (v == .bool and v.bool) or v == .object;
        },
        else => {},
    };
    out.definition = provided(get(caps, "definitionProvider"));
    out.hover = provided(get(caps, "hoverProvider"));
    out.references = provided(get(caps, "referencesProvider"));
    if (get(caps, "renameProvider")) |r| {
        out.rename = provided(r);
        if (get(r, "prepareProvider")) |pp| out.prepare_rename = pp == .bool and pp.bool;
    }
    if (get(caps, "signatureHelpProvider")) |sh| if (sh == .object) {
        out.signature = true;
        for ([_][]const u8{ "triggerCharacters", "retriggerCharacters" }) |key| if (get(sh, key)) |ts| if (ts == .array) for (ts.array.items) |t| {
            if (t != .string or t.string.len == 0 or out.sig_len == out.sig_buf.len) continue;
            const ch = t.string[t.string.len - 1];
            if (!std.ascii.isPrint(ch) or std.ascii.isAlphanumeric(ch) or ch == '_') continue;
            if (std.mem.indexOfScalar(u8, out.signatureTriggers(), ch) != null) continue;
            out.sig_buf[out.sig_len] = ch;
            out.sig_len += 1;
        };
    };
    out.document_symbol = provided(get(caps, "documentSymbolProvider"));
    out.workspace_symbol = provided(get(caps, "workspaceSymbolProvider"));
    out.inlay_hint = provided(get(caps, "inlayHintProvider"));
    if (get(caps, "codeLensProvider")) |cl| if (cl == .object) {
        out.code_lens = true;
        if (get(cl, "resolveProvider")) |rp| out.code_lens_resolve = rp == .bool and rp.bool;
    };
    if (get(caps, "diagnosticProvider")) |dp| if (dp == .object) {
        out.diagnostic = true;
        if (wholeString(dp, "identifier", out.diagnostic_id_buf.len)) |ident| if (printable(ident)) {
            @memcpy(out.diagnostic_id_buf[0..ident.len], ident);
            out.diagnostic_id_len = @intCast(ident.len);
        };
    };
    out.formatting = provided(get(caps, "documentFormattingProvider"));
    out.range_formatting = provided(get(caps, "documentRangeFormattingProvider"));
    if (get(caps, "codeActionProvider")) |a| {
        out.code_action = provided(a);
        if (get(a, "resolveProvider")) |rp| out.code_action_resolve = rp == .bool and rp.bool;
    }
    if (get(caps, "completionProvider")) |cp| if (cp == .object) {
        out.completion = true;
        if (get(cp, "triggerCharacters")) |ts| if (ts == .array) for (ts.array.items) |t| {
            if (t != .string or t.string.len == 0 or out.trigger_len == out.trigger_buf.len) continue;
            const ch = t.string[t.string.len - 1];
            if (!std.ascii.isPrint(ch) or std.ascii.isAlphanumeric(ch) or ch == ' ' or ch == '_') continue;
            if (std.mem.indexOfScalar(u8, out.triggers(), ch) != null) continue;
            out.trigger_buf[out.trigger_len] = ch;
            out.trigger_len += 1;
        };
    };
    if (encoding == .string and std.mem.eql(u8, encoding.string, "utf-8")) out.encoding = .utf8;
    return out;
}

fn syncKind(k: i64) Sync {
    return switch (k) {
        1 => .full,
        2 => .incremental,
        else => .none,
    };
}

fn provided(v: ?std.json.Value) bool {
    const x = v orelse return false;
    return (x == .bool and x.bool) or x == .object;
}

/// The first place a definition reply names: a `Location`, a list of
/// them, or a list of `LocationLink`s.
fn definitionOf(id: u64, result: std.json.Value) Definition {
    const first = switch (result) {
        .array => |a| if (a.items.len > 0) a.items[0] else return .{ .id = id },
        .object => result,
        else => return .{ .id = id },
    };
    if (get(first, "targetUri")) |u| {
        const range = get(first, "targetSelectionRange") orelse get(first, "targetRange") orelse return .{ .id = id };
        if (u != .string) return .{ .id = id };
        return .{ .id = id, .uri = u.string, .range = rangeOf(range) orelse return .{ .id = id } };
    }
    const u = get(first, "uri") orelse return .{ .id = id };
    if (u != .string) return .{ .id = id };
    return .{ .id = id, .uri = u.string, .range = rangeOf(get(first, "range") orelse return .{ .id = id }) orelse return .{ .id = id } };
}

/// A hover's contents as plain text: a string, `{language, value}`, a
/// list of those (blank lines between), or `MarkupContent`; Markdown
/// kept as written (code fences as lines). At most `max_hover` bytes.
fn hoverText(arena: std.mem.Allocator, contents: std.json.Value) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const parts: []const std.json.Value = switch (contents) {
        .array => |a| a.items,
        else => (&contents)[0..1],
    };
    for (parts) |p| {
        const text = switch (p) {
            .string => |s| s,
            .object => if (get(p, "value")) |v| (if (v == .string) v.string else continue) else continue,
            else => continue,
        };
        if (text.len == 0) continue;
        if (out.items.len > 0) try out.appendSlice(arena, "\n\n");
        // A MarkedString's `{language, value}`: code in that language, as
        // the spec shows it (#379 review), fenced past any ``` inside.
        const lang = if (p == .object) get(p, "language") else null;
        if (lang != null and lang.? == .string and std.mem.indexOfAny(u8, lang.?.string, "`\n") == null) {
            const ticks = @max(3, longestTicks(text) + 1);
            try out.appendNTimes(arena, '`', ticks);
            try out.print(arena, "{s}\n{s}\n", .{ lang.?.string, text });
            try out.appendNTimes(arena, '`', ticks);
        } else try out.appendSlice(arena, text);
        if (out.items.len >= max_hover) break;
    }
    var n = @min(out.items.len, max_hover);
    while (n > 0 and n < out.items.len and out.items[n] & 0xC0 == 0x80) n -= 1;
    return sanitize(arena, out.items[0..n]);
}

/// Whether a hover's contents are MarkupContent of kind `plaintext`.
fn plainKind(contents: std.json.Value) bool {
    if (contents != .object) return false;
    const k = get(contents, "kind") orelse return false;
    return k == .string and std.mem.eql(u8, k.string, "plaintext");
}

/// The longest run of backticks in `text`.
pub fn longestTicks(text: []const u8) usize {
    var best: usize = 0;
    var run: usize = 0;
    for (text) |c| {
        run = if (c == '`') run + 1 else 0;
        best = @max(best, run);
    }
    return best;
}

/// A references reply's places: a list of `Location`s (null: none).
fn locationsOf(arena: std.mem.Allocator, result: std.json.Value) error{OutOfMemory}![]const Location {
    if (result != .array) return &.{};
    var out: std.ArrayList(Location) = .empty;
    for (result.array.items[0..@min(result.array.items.len, max_locations)]) |v| {
        const u = get(v, "uri") orelse continue;
        if (u != .string) continue;
        try out.append(arena, .{ .uri = u.string, .range = rangeOf(get(v, "range") orelse continue) orelse continue });
    }
    return out.items;
}

/// `prepareRename`'s reply: a `Range`, `{range, placeholder}`,
/// `{defaultBehavior}`, or null (can't be renamed).
fn prepareOf(id: u64, result: std.json.Value) @FieldType(Heard, "prepare_rename") {
    if (result != .object) return .{ .id = id, .refused = "" };
    if (get(result, "defaultBehavior")) |d| return if (d == .bool and d.bool) .{ .id = id } else .{ .id = id, .refused = "" };
    if (get(result, "range")) |r| return .{ .id = id, .range = rangeOf(r) orelse return .{ .id = id, .refused = "" }, .placeholder = stringOf(result, "placeholder", 1024) };
    return .{ .id = id, .range = rangeOf(result) orelse return .{ .id = id, .refused = "" } };
}

/// A `WorkspaceEdit`'s text edits by file: `documentChanges` (each a
/// `TextDocumentEdit`) when it has them, else `changes`. One that also
/// creates, renames or deletes files, or past the limits, is
/// `unsupported`: applied in part, it would leave the files half done.
fn workspaceEditOf(arena: std.mem.Allocator, v: std.json.Value) error{OutOfMemory}!WorkspaceEdit {
    const no: WorkspaceEdit = .{ .unsupported = true };
    if (v != .object) return no;
    var files: std.ArrayList(FileEdit) = .empty;
    var total: usize = 0;
    if (get(v, "documentChanges")) |dc| {
        if (dc != .array or dc.array.items.len > max_edit_files) return no;
        for (dc.array.items) |d| {
            if (get(d, "kind") != null) return no; // create, rename, delete
            const td = get(d, "textDocument") orelse return no;
            const u = get(td, "uri") orelse return no;
            if (u != .string) return no;
            const ver = get(td, "version");
            const edits = try textEditsOf(arena, get(d, "edits") orelse return no, &total) orelse return no;
            try files.append(arena, .{ .uri = u.string, .version = if (ver != null and ver.? == .integer) ver.?.integer else null, .edits = edits });
        }
    } else if (get(v, "changes")) |ch| {
        if (ch != .object or ch.object.count() > max_edit_files) return no;
        var it = ch.object.iterator();
        while (it.next()) |kv| {
            const edits = try textEditsOf(arena, kv.value_ptr.*, &total) orelse return no;
            try files.append(arena, .{ .uri = kv.key_ptr.*, .edits = edits });
        }
    }
    return .{ .files = files.items };
}

/// A list of `TextEdit`s (an annotated one read alike); null when one
/// isn't, or past `max_text_edits` with `total`.
fn textEditsOf(arena: std.mem.Allocator, v: std.json.Value, total: *usize) error{OutOfMemory}!?[]const TextEdit {
    if (v != .array) return null;
    total.* += v.array.items.len;
    if (total.* > max_text_edits) return null;
    const out = try arena.alloc(TextEdit, v.array.items.len);
    for (v.array.items, out) |e, *o| {
        const t = get(e, "newText") orelse return null;
        if (t != .string) return null;
        o.* = .{ .range = rangeOf(get(e, "range") orelse return null) orelse return null, .text = t.string };
    }
    return out;
}

/// Signature help's active signature and parameter.
fn signatureOf(arena: std.mem.Allocator, id: u64, result: std.json.Value) error{OutOfMemory}!@FieldType(Heard, "signature") {
    const sigs = get(result, "signatures") orelse return .{ .id = id };
    if (sigs != .array or sigs.array.items.len == 0) return .{ .id = id };
    const which = intOf(get(result, "activeSignature")) orelse 0;
    const sig = sigs.array.items[if (which < sigs.array.items.len) which else 0];
    const label = try sanitize(arena, stringOf(sig, "label", 1024) orelse return .{ .id = id });
    var out: @FieldType(Heard, "signature") = .{ .id = id, .label = label };
    if (get(sig, "documentation")) |d| out.doc = try hoverText(arena, d);
    const params = get(sig, "parameters") orelse return out;
    if (params != .array) return out;
    const k = intOf(get(sig, "activeParameter")) orelse intOf(get(result, "activeParameter")) orelse 0;
    if (k >= params.array.items.len) return out;
    const pl = get(params.array.items[k], "label") orelse return out;
    switch (pl) {
        // A substring of the label: its first place.
        .string => |t| if (t.len > 0) if (std.mem.indexOf(u8, label, t)) |at| {
            out.bold = .{ at, at + t.len };
        },
        // Offsets into the label, in UTF-16 units.
        .array => |a| if (a.items.len == 2) if (intOf(a.items[0])) |s| if (intOf(a.items[1])) |e| if (s <= e) {
            out.bold = .{ utf16Bytes(label, s), utf16Bytes(label, e) };
        },
        else => {},
    }
    return out;
}

/// A non-negative integer, else null.
fn intOf(v: ?std.json.Value) ?usize {
    const x = v orelse return null;
    return if (x == .integer and x.integer >= 0) @intCast(x.integer) else null;
}

/// The byte offset in `text` after `units` UTF-16 code units (clamped).
fn utf16Bytes(text: []const u8, units: usize) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len and n < units) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        if (i + len > text.len) break;
        n += if (len == 4) 2 else 1;
        i += len;
    }
    return i;
}

/// Document symbols (`DocumentSymbol`s, nested, or flat
/// `SymbolInformation`s) or workspace symbols, flattened in order.
fn symbolsOf(arena: std.mem.Allocator, result: std.json.Value) error{OutOfMemory}![]const Symbol {
    var out: std.ArrayList(Symbol) = .empty;
    if (result == .array) try symbolsInto(arena, &out, result.array.items, 0);
    return out.items;
}

fn symbolsInto(arena: std.mem.Allocator, out: *std.ArrayList(Symbol), list: []const std.json.Value, depth: u8) error{OutOfMemory}!void {
    for (list) |v| {
        if (out.items.len >= max_symbols) return;
        const name = try sanitize(arena, stringOf(v, "name", 256) orelse continue);
        var s: Symbol = .{ .name = name, .range = undefined, .selection = undefined, .depth = depth };
        if (get(v, "kind")) |k| if (k == .integer and k.integer >= 1 and k.integer <= 26) {
            s.kind = @intCast(k.integer);
        };
        if (get(v, "location")) |loc| {
            // SymbolInformation, or a WorkspaceSymbol (its range optional).
            const u = get(loc, "uri") orelse continue;
            if (u != .string) continue;
            s.uri = u.string;
            s.range = if (get(loc, "range")) |r| rangeOf(r) orelse continue else .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 0, .character = 0 } };
            s.selection = s.range;
            s.detail = try sanitize(arena, stringOf(v, "containerName", 256) orelse "");
        } else {
            s.range = rangeOf(get(v, "range") orelse continue) orelse continue;
            s.selection = if (get(v, "selectionRange")) |r| rangeOf(r) orelse s.range else s.range;
            s.detail = try sanitize(arena, stringOf(v, "detail", 256) orelse "");
        }
        try out.append(arena, s);
        if (get(v, "children")) |ch| if (ch == .array and depth + 1 < max_symbol_depth) try symbolsInto(arena, out, ch.array.items, depth + 1);
    }
}

/// At most `max` bytes of `t`, cut before a character, never in one.
fn cutUtf8(t: []const u8, max: usize) []const u8 {
    if (t.len <= max) return t;
    var n = max;
    while (n > 0 and t[n] & 0xc0 == 0x80) n -= 1;
    return t[0..n];
}

/// A codeLens reply's lenses: each with a start line; a command's
/// title a string or the lens has none; at most `max_code_lenses`.
fn lensesOf(arena: std.mem.Allocator, result: std.json.Value) error{OutOfMemory}![]const CodeLens {
    if (result != .array) return &.{};
    var out: std.ArrayList(CodeLens) = .empty;
    for (result.array.items) |v| {
        if (out.items.len == max_code_lenses) break;
        try out.append(arena, try lensOf(arena, v) orelse continue);
    }
    return out.items;
}

/// One lens, or null when it doesn't read.
fn lensOf(arena: std.mem.Allocator, v: std.json.Value) error{OutOfMemory}!?CodeLens {
    const from = get(get(v, "range") orelse return null, "start") orelse return null;
    const line = get(from, "line") orelse return null;
    if (line != .integer or line.integer < 0 or line.integer > std.math.maxInt(u32)) return null;
    var title: []const u8 = "";
    var command: []const u8 = "";
    if (get(v, "command")) |cmd| if (get(cmd, "title")) |t| if (t == .string) {
        title = t.string;
        command = try std.json.Stringify.valueAlloc(arena, cmd, .{});
    };
    return .{ .line = @intCast(line.integer), .title = title, .command = command, .raw = try std.json.Stringify.valueAlloc(arena, v, .{}) };
}

/// Inlay hints: a string label, or parts joined.
fn inlayHintsOf(arena: std.mem.Allocator, result: std.json.Value) error{OutOfMemory}![]const InlayHint {
    if (result != .array) return &.{};
    var out: std.ArrayList(InlayHint) = .empty;
    for (result.array.items[0..@min(result.array.items.len, max_inlay_hints)]) |v| {
        const at = positionOf(get(v, "position") orelse continue) orelse continue;
        const l = get(v, "label") orelse continue;
        var text: std.ArrayList(u8) = .empty;
        switch (l) {
            .string => |t| try text.appendSlice(arena, cutUtf8(t, 256)),
            .array => |parts| for (parts.items) |part| if (stringOf(part, "value", 256)) |t| {
                if (text.items.len + t.len > 256) break;
                try text.appendSlice(arena, t);
            },
            else => continue,
        }
        if (text.items.len == 0) continue;
        try out.append(arena, .{ .at = at, .label = try sanitize(arena, std.mem.trim(u8, text.items, " ")) });
    }
    return out.items;
}

/// A code action reply's actions and commands, in order.
fn actionsOf(arena: std.mem.Allocator, result: std.json.Value) error{OutOfMemory}![]const Action {
    if (result != .array) return &.{};
    var out: std.ArrayList(Action) = .empty;
    for (result.array.items[0..@min(result.array.items.len, max_actions)]) |v| if (try actionOf(arena, v)) |a| try out.append(arena, a);
    return out.items;
}

/// A `CodeAction`, or a `Command` (its `command` a string).
pub fn actionOf(arena: std.mem.Allocator, v: std.json.Value) error{OutOfMemory}!?Action {
    const title = stringOf(v, "title", 256) orelse return null;
    var a: Action = .{ .title = try sanitize(arena, title), .raw = v };
    if (get(v, "command")) |cmd| {
        if (cmd == .string) {
            a.command = v; // a bare Command
            return a;
        }
        if (cmd == .object) a.command = cmd;
    }
    if (get(v, "edit")) |e| a.edit = try workspaceEditOf(arena, e);
    if (get(v, "disabled")) |d| a.disabled = try sanitize(arena, stringOf(d, "reason", 256) orelse "");
    if (get(v, "isPreferred")) |p| a.preferred = p == .bool and p.bool;
    return a;
}

fn get(v: std.json.Value, key: []const u8) ?std.json.Value {
    return if (v == .object) v.object.get(key) else null;
}

fn rangeOf(v: std.json.Value) ?Range {
    return .{ .start = positionOf(get(v, "start") orelse return null) orelse return null, .end = positionOf(get(v, "end") orelse return null) orelse return null };
}

/// Lines and characters past `u32` are clamped (the text's end anyway);
/// negative ones, or not integers, aren't positions.
/// A JSON `Position` read (#570: a lens command's argument).
pub fn positionFrom(v: std.json.Value) ?position.Position {
    return positionOf(v);
}

fn positionOf(v: std.json.Value) ?position.Position {
    const l = get(v, "line") orelse return null;
    const ch = get(v, "character") orelse return null;
    if (l != .integer or ch != .integer or l.integer < 0 or ch.integer < 0) return null;
    return .{ .line = std.math.lossyCast(u32, l.integer), .character = std.math.lossyCast(u32, ch.integer) };
}

// --- what goes out

fn request(c: *Client, kind: Kind, params: anytype) error{OutOfMemory}!void {
    try c.pending.ensureUnusedCapacity(c.gpa, 1);
    const id = c.next_id;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(c.gpa);
    const method = switch (kind) {
        .initialize => "initialize",
        .definition => "textDocument/definition",
        .hover => "textDocument/hover",
        .completion => "textDocument/completion",
        .references => "textDocument/references",
        .prepare_rename => "textDocument/prepareRename",
        .rename => "textDocument/rename",
        .code_action => "textDocument/codeAction",
        .resolve => "codeAction/resolve",
        .execute => "workspace/executeCommand",
        .signature => "textDocument/signatureHelp",
        .document_symbol => "textDocument/documentSymbol",
        .workspace_symbol => "workspace/symbol",
        .inlay_hint => "textDocument/inlayHint",
        .code_lens => "textDocument/codeLens",
        .code_lens_resolve => "codeLens/resolve",
        .formatting => "textDocument/formatting",
        .range_formatting => "textDocument/rangeFormatting",
        .diagnostic => "textDocument/diagnostic",
        .shutdown => "shutdown",
    };
    if (@TypeOf(params) == @TypeOf(null))
        try c.encode(&body, .{ .jsonrpc = "2.0", .id = id, .method = method })
    else
        try c.encode(&body, .{ .jsonrpc = "2.0", .id = id, .method = method, .params = params });
    try c.queue(body.items);
    c.next_id += 1;
    // Its write found the server gone (killed, the queue dropped): no
    // answer to wait for. A write that would block stays queued.
    if (c.state == .dead) return;
    c.pending.putAssumeCapacity(id, kind);
}

fn notify(c: *Client, method: []const u8, params: anytype) error{OutOfMemory}!void {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(c.gpa);
    if (@TypeOf(params) == @TypeOf(null))
        try c.encode(&body, .{ .jsonrpc = "2.0", .method = method })
    else
        try c.encode(&body, .{ .jsonrpc = "2.0", .method = method, .params = params });
    try c.queue(body.items);
}

fn reply(c: *Client, id: std.json.Value, result: anytype) error{OutOfMemory}!void {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(c.gpa);
    try c.encode(&body, .{ .jsonrpc = "2.0", .id = id, .result = result });
    try c.queue(body.items);
}

fn encode(c: *Client, body: *std.ArrayList(u8), value: anytype) error{OutOfMemory}!void {
    var w: std.Io.Writer.Allocating = .fromArrayList(c.gpa, body);
    defer body.* = w.toArrayList();
    std.json.Stringify.value(value, .{}, &w.writer) catch return error.OutOfMemory;
}

/// Frames `body` into the output and writes what it can at once.
/// `id` when its request went to a live server; null when writing it
/// found the server gone (nothing will answer it).
fn taken(c: *const Client, id: u64) ?u64 {
    return if (c.pending.contains(id)) id else null;
}

fn queue(c: *Client, body: []const u8) error{OutOfMemory}!void {
    if (c.state == .dead) return;
    try framing.write(c.gpa, &c.out, body);
    c.writable();
}

/// A whole text as valid UTF-8 (bytes that aren't: U+FFFD), for JSON.
/// Whether every op inserts and removes whole characters at character
/// boundaries of the text as it is then (`old` with the ops before it).
fn whole(old: *const Rope, ops: []const Buffer.Op) error{OutOfMemory}!bool {
    var text = old.clone();
    defer text.deinit();
    for (ops) |op| {
        if (!std.unicode.utf8ValidateSlice(op.inserted) or !std.unicode.utf8ValidateSlice(op.removed)) return false;
        for ([_]usize{ op.at, op.at + op.removed.len }) |at| {
            if (at < text.len() and text.byteAt(at) & 0xC0 == 0x80) return false;
        }
        const next = try text.replace(op.at, op.at + op.removed.len, op.inserted);
        text.deinit();
        text = next;
    }
    return true;
}

fn textOf(gpa: std.mem.Allocator, r: *const Rope) error{OutOfMemory}![]u8 {
    const raw = try r.dupe(gpa, 0, r.len());
    if (std.unicode.utf8ValidateSlice(raw)) return raw;
    defer gpa.free(raw);
    return sanitize(gpa, raw);
}

/// `text`, its bytes that aren't UTF-8 replaced by U+FFFD (one unit, as
/// `position.zig` counts them), in `gpa`.
pub fn sanitize(gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    if (std.unicode.utf8ValidateSlice(text)) return gpa.dupe(u8, text);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        if (n > 0 and i + n <= text.len and std.unicode.utf8ValidateSlice(text[i..][0..n])) {
            try out.appendSlice(gpa, text[i..][0..n]);
            i += n;
        } else {
            try out.appendSlice(gpa, "\u{FFFD}");
            i += 1;
        }
    }
    return out.toOwnedSlice(gpa);
}

/// A write to a pipe whose reader is gone raises SIGPIPE, which kills
/// the process unless handled: made EPIPE (ignored), unless the
/// program already handles it.
fn ignoreSigpipe() void {
    if (builtin.os.tag != .linux) return;
    var old: linux.Sigaction = undefined;
    _ = linux.sigaction(.PIPE, null, &old);
    if (old.handler.handler != linux.SIG.DFL) return;
    const ign: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(.PIPE, &ign, null);
}

/// Starts `argv` as a process with piped stdin and stdout (stderr is
/// swala's), its pipes nonblocking.
pub fn spawn(io: std.Io, argv: []const []const u8, env: ?*const std.process.Environ.Map) LaunchError!Pipes {
    return spawnWith(io, argv, env, .inherit);
}

/// `spawn`, its stderr swala's (`inherit`) or piped (`pipe`, #361: the
/// Output panel's channel), nonblocking too.
pub fn spawnWith(io: std.Io, argv: []const []const u8, env: ?*const std.process.Environ.Map, errors: enum { inherit, pipe }) LaunchError!Pipes {
    // Windows' go through zui's `Sources` (`pipes.spawnChild`, #670).
    if (builtin.os.tag != .linux) return error.Failed;
    const child = std.process.spawn(io, .{ .argv = argv, .environ_map = env, .stdin = .pipe, .stdout = .pipe, .stderr = if (errors == .pipe) .pipe else .inherit }) catch |e| return switch (e) {
        error.FileNotFound => error.NotFound,
        error.OutOfMemory => error.OutOfMemory,
        else => {
            log.warn("{s}: not started: {t}", .{ argv[0], e });
            return error.Failed;
        },
    };
    const p: Pipes = .{ .to_server = .{ .fd = child.stdin.?.handle }, .from_server = .{ .fd = child.stdout.?.handle }, .errors = if (child.stderr) |e| .{ .fd = e.handle } else .none, .pid = child.id.? };
    for ([_]i32{ p.to_server.fdOf(), p.from_server.fdOf(), p.errors.fdOf() }) |fd| {
        if (fd < 0) continue;
        const flags = linux.fcntl(fd, linux.F.GETFL, 0);
        _ = linux.fcntl(fd, linux.F.SETFL, flags | @as(usize, @as(u32, @bitCast(linux.O{ .NONBLOCK = true }))));
    }
    return p;
}

const testing = std.testing;
const fake = @import("test_server.zig");
const Fake = fake.Fake;

const incremental = "{\"capabilities\":{\"textDocumentSync\":{\"openClose\":true,\"change\":2,\"save\":{}},\"definitionProvider\":true,\"hoverProvider\":true}}";

/// What a test's client and fake share.
const Rig = struct {
    arena: std.heap.ArenaAllocator,
    f: Fake,
    c: Client,
    heard: std.ArrayList(Heard) = .empty,

    fn init(r: *Rig) void {
        r.* = .{ .arena = .init(testing.allocator), .f = .init(testing.allocator), .c = .init(testing.allocator) };
    }

    fn deinit(r: *Rig) void {
        r.c.deinit();
        r.f.deinit();
        r.arena.deinit();
    }

    fn a(r: *Rig) std.mem.Allocator {
        return r.arena.allocator();
    }

    fn pump(r: *Rig) !void {
        try fake.pump(&r.f, &r.c, r.a(), &r.heard);
    }

    fn ready(r: *Rig, result: []const u8) !void {
        try fake.ready(&r.f, &r.c, r.a(), result);
    }

    fn send(r: *Rig, comptime fmt: []const u8, args: anytype) !void {
        try r.f.send(try std.fmt.allocPrint(r.a(), fmt, args));
        try r.pump();
    }
};

test "a server's settings go as initializationOptions" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const opts = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "{\"checkOnSave\":true}", .{});
    try r.c.start(r.f.launch(), &.{"fake"}, "file:///project", opts);
    try r.pump();
    const init_ = (try r.f.named(try r.f.received(), "initialize"))[0];
    try testing.expect(init_.object.get("params").?.object.get("initializationOptions").?.object.get("checkOnSave").?.bool);
}

test "initialize's capabilities are JSON objects, never empty arrays (zls and marksman refuse those)" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.c.start(r.f.launch(), &.{"fake"}, "file:///project", null);
    try r.pump();
    const init_ = (try r.f.named(try r.f.received(), "initialize"))[0];
    const caps = init_.object.get("params").?.object.get("capabilities").?;
    // Every capability is an object; the spec's lists are filled ones.
    const Walk = struct {
        fn check(v: std.json.Value, depth: u8) !void {
            switch (v) {
                .object => |o| for (o.values()) |x| try check(x, depth + 1),
                .array => |a| try testing.expect(a.items.len > 0),
                else => {},
            }
        }
    };
    try Walk.check(caps, 0);
    for ([_][]const u8{ "references", "inlayHint", "formatting", "rangeFormatting" }) |k|
        try testing.expect(caps.object.get("textDocument").?.object.get(k).? == .object);
    for ([_][]const u8{ "executeCommand", "symbol" }) |k|
        try testing.expect(caps.object.get("workspace").?.object.get(k).? == .object);
}

test "initialize offers UTF-8 and UTF-16; the server's pick is used, UTF-16 without one" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.c.start(r.f.launch(), &.{"fake"}, "file:///project", null);
    try r.pump();
    const init_ = (try r.f.named(try r.f.received(), "initialize"))[0];
    try testing.expect(init_.object.get("params").?.object.get("initializationOptions") == null);
    const caps = init_.object.get("params").?.object.get("capabilities").?;
    const encs = caps.object.get("general").?.object.get("positionEncodings").?.array.items;
    try testing.expectEqualStrings("utf-8", encs[0].string);
    try testing.expectEqualStrings("utf-16", encs[1].string);
    try testing.expectEqualStrings("file:///project", init_.object.get("params").?.object.get("rootUri").?.string);
    try testing.expectEqual(.starting, r.c.state);
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"capabilities\":{{\"positionEncoding\":\"utf-8\",\"textDocumentSync\":1}}}}}}", .{init_.object.get("id").?.integer});
    try testing.expectEqual(.ready, r.c.state);
    try testing.expectEqual(.utf8, r.c.caps.encoding);
    try testing.expectEqualStrings("", r.c.serverInfo());
    try testing.expectEqual(.full, r.c.caps.sync);
    try testing.expect(r.c.caps.open_close);
    try testing.expectEqual(Heard.ready, r.heard.items[0]);
    try testing.expectEqual(1, (try r.f.named(try r.f.received(), "initialized")).len);

    var u: Rig = undefined;
    u.init();
    defer u.deinit();
    try u.ready("{\"capabilities\":{\"positionEncoding\":\"utf-32\"}}");
    try testing.expectEqual(.utf16, u.c.caps.encoding);
    try testing.expectEqual(.none, u.c.caps.sync);
}

/// The fake's copy of a document, changed as `didChange` says.
fn apply(gpa: std.mem.Allocator, text: *std.ArrayList(u8), change: std.json.Value, enc: position.Encoding) !void {
    const new = change.object.get("text").?.string;
    const range = change.object.get("range") orelse {
        text.clearRetainingCapacity();
        return text.appendSlice(gpa, new);
    };
    var rope = try Rope.init(gpa, text.items);
    defer rope.deinit();
    const from = position.offset(&rope, positionOf(range.object.get("start").?).?, enc);
    const to = position.offset(&rope, positionOf(range.object.get("end").?).?, enc);
    try text.replaceRange(gpa, from, to - from, new);
}

test "edits go as incremental changes the server can apply: insert, a multi-cursor delete, undo; versions go up" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    const gpa = testing.allocator;
    try r.ready(incremental);
    var e = try @import("../Editor.zig").init(gpa, "a\u{1F600}b\nline two\n");
    defer e.deinit();
    var doc: Doc = .{ .uri = try gpa.dupe(u8, "file:///project/a.zig"), .language = "zig" };
    defer doc.deinit(gpa);
    try r.c.didOpen(&doc, &e.buffer);
    try r.pump();
    const opened = (try r.f.named(try r.f.received(), "textDocument/didOpen"))[0].object.get("params").?.object.get("textDocument").?;
    var copy: std.ArrayList(u8) = .empty;
    defer copy.deinit(gpa);
    try copy.appendSlice(gpa, opened.object.get("text").?.string);
    try testing.expectEqual(1, opened.object.get("version").?.integer);

    // Frame 1: typed after the emoji (a UTF-16 pair before it).
    try e.run(0, .{ .select = .{ .tail = 5, .head = 5 } });
    try e.run(0, .{ .insert = .{ .text = "XY" } });
    try r.c.didChange(&doc, &e.buffer);
    // Frame 2: two cursors deleting, then undo of the typing.
    try e.run(0, .{ .select = .{ .tail = 1, .head = 1 } });
    try e.run(0, .{ .add_cursor_at = .{ .at = 10 } });
    try e.run(0, .{ .delete = .{ .forward = true } });
    try e.run(0, .{ .collapse = .{} });
    try e.run(0, .{ .undo = .{} });
    try r.c.didChange(&doc, &e.buffer);
    try r.c.didChange(&doc, &e.buffer); // nothing new: nothing sent
    try r.pump();
    const changes = try r.f.named(try r.f.received(), "textDocument/didChange");
    try testing.expectEqual(2, changes.len);
    var version: i64 = 1;
    for (changes) |m| {
        const p = m.object.get("params").?.object;
        const v = p.get("textDocument").?.object.get("version").?.integer;
        try testing.expect(v > version);
        version = v;
        for (p.get("contentChanges").?.array.items) |ch| {
            try testing.expect(ch.object.get("range") != null);
            try apply(gpa, &copy, ch, .utf16);
        }
    }
    const now = try e.text(gpa);
    defer gpa.free(now);
    try testing.expectEqualStrings(now, copy.items);
    try testing.expectEqual(e.buffer.log.items.len, doc.sent);
}

test "selection commands at many cursors reach the server as changes it can apply, their undo too (#3)" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    const gpa = testing.allocator;
    try r.ready(incremental);
    const Editor = @import("../Editor.zig");
    var e = try Editor.init(gpa, "b=2 \u{1F600}\nc=3\na=1  \n");
    defer e.deinit();
    var doc: Doc = .{ .uri = try gpa.dupe(u8, "file:///project/a.zig"), .language = "zig" };
    defer doc.deinit(gpa);
    try r.c.didOpen(&doc, &e.buffer);
    try r.pump();
    var copy: std.ArrayList(u8) = .empty;
    defer copy.deinit(gpa);
    try copy.appendSlice(gpa, (try r.f.named(try r.f.received(), "textDocument/didOpen"))[0].object.get("params").?.object.get("textDocument").?.object.get("text").?.string);
    try e.run(0, .{ .select_all = .{} });
    try e.run(0, .{ .split_lines = .{} });
    try e.run(0, .{ .trim_selections = .{} });
    try e.run(0, .{ .replace_in_selections = .{ .pattern = "(\\w)=(\\d)", .with = "$2:$1" } });
    try r.c.didChange(&doc, &e.buffer);
    try e.run(0, .{ .upper_case = .{} });
    try e.run(0, .{ .sort_selections = .{} });
    try e.run(0, .{ .number_selections = .{} });
    try e.run(0, .{ .undo = .{} });
    try e.run(0, .{ .align_selections = .{} });
    try r.c.didChange(&doc, &e.buffer);
    try r.pump();
    for (try r.f.named(try r.f.received(), "textDocument/didChange")) |m| {
        for (m.object.get("params").?.object.get("contentChanges").?.array.items) |ch| try apply(gpa, &copy, ch, .utf16);
    }
    const now = try e.text(gpa);
    defer gpa.free(now);
    try testing.expectEqualStrings(now, copy.items);
    try testing.expectEqual(e.buffer.log.items.len, doc.sent);
}

test "a character typed a byte at a time reaches the server whole: the edit that completes it sends the whole text" {
    const gpa = testing.allocator;
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.ready(incremental);
    var e = try @import("../Editor.zig").init(gpa, "ab");
    defer e.deinit();
    var doc: Doc = .{ .uri = try gpa.dupe(u8, "file:///p/a"), .language = "zig" };
    defer doc.deinit(gpa);
    try r.c.didOpen(&doc, &e.buffer);
    try r.pump();
    var copy: std.ArrayList(u8) = .empty;
    defer copy.deinit(gpa);
    try copy.appendSlice(gpa, (try r.f.named(try r.f.received(), "textDocument/didOpen"))[0].object.get("params").?.object.get("textDocument").?.object.get("text").?.string);
    // One frame with half of "é", the next with the rest; then both
    // halves of another in one frame.
    for ([_][]const []const u8{ &.{"\xc3"}, &.{"\xa9"}, &.{ "\xc3", "\xa9" } }, [_]usize{ 1, 2, 3 }) |parts, at| {
        for (parts, 0..) |part, k| try e.buffer.edit(0, &.{.{ .from = at + k, .to = at + k, .text = part }});
        try r.c.didChange(&doc, &e.buffer);
    }
    try r.pump();
    for (try r.f.named(try r.f.received(), "textDocument/didChange")) |m| {
        for (m.object.get("params").?.object.get("contentChanges").?.array.items) |ch| {
            if (ch.object.get("range") == null) {
                copy.clearRetainingCapacity();
                try copy.appendSlice(gpa, ch.object.get("text").?.string);
            } else try apply(gpa, &copy, ch, .utf16);
        }
    }
    try testing.expectEqualStrings("a\u{e9}\u{e9}b", copy.items);
}

test "a server syncing whole documents gets the whole text; so does one past 256 ops" {
    const gpa = testing.allocator;
    for ([_][]const u8{ "{\"capabilities\":{\"textDocumentSync\":1}}", incremental }) |caps| {
        var r: Rig = undefined;
        r.init();
        defer r.deinit();
        try r.ready(caps);
        var e = try @import("../Editor.zig").init(gpa, &@as([300]u8, @splat('x')));
        defer e.deinit();
        var doc: Doc = .{ .uri = try gpa.dupe(u8, "file:///p/a"), .language = "zig" };
        defer doc.deinit(gpa);
        try r.c.didOpen(&doc, &e.buffer);
        const ops: usize = if (caps.len == incremental.len) 300 else 1;
        for (0..ops) |i| try e.buffer.edit(0, &.{.{ .from = i, .to = i + 1, .text = "y" }});
        try r.c.didChange(&doc, &e.buffer);
        try r.pump();
        const ch = (try r.f.named(try r.f.received(), "textDocument/didChange"))[0].object.get("params").?.object.get("contentChanges").?.array.items;
        try testing.expectEqual(1, ch.len);
        try testing.expectEqual(null, ch[0].object.get("range"));
        const now = try e.text(gpa);
        defer gpa.free(now);
        try testing.expectEqualStrings(now, ch[0].object.get("text").?.string);
    }
}

test "completion (#226): asked with its trigger; a list or a CompletionList read; hostile items left out" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    const gpa = testing.allocator;
    try r.ready("{\"capabilities\":{\"textDocumentSync\":2,\"completionProvider\":{\"triggerCharacters\":[\".\",\"::\"]}}}");
    try testing.expect(r.c.caps.completion);
    try testing.expectEqualStrings(".:", r.c.caps.triggers());
    var e = try @import("../Editor.zig").init(gpa, "std.");
    defer e.deinit();
    var doc: Doc = .{ .uri = try gpa.dupe(u8, "file:///p/a.zig"), .language = "zig" };
    defer doc.deinit(gpa);
    try r.c.didOpen(&doc, &e.buffer);
    const id = (try r.c.askCompletion(&doc, 4, '.')).?;
    try r.pump();
    const asked = (try r.f.named(try r.f.received(), "textDocument/completion"))[0].object.get("params").?.object;
    try testing.expectEqual(2, asked.get("context").?.object.get("triggerKind").?.integer);
    try testing.expectEqualStrings(".", asked.get("context").?.object.get("triggerCharacter").?.string);
    r.heard.clearRetainingCapacity();
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"isIncomplete\":true,\"items\":[" ++
        "{{\"label\":\"debug\",\"kind\":3,\"detail\":\"fn\",\"sortText\":\"b\",\"insertTextFormat\":2," ++
        "\"textEdit\":{{\"range\":{{\"start\":{{\"line\":0,\"character\":4}},\"end\":{{\"line\":0,\"character\":4}}}},\"newText\":\"debug($1)\"}}," ++
        "\"additionalTextEdits\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":0}},\"end\":{{\"line\":0,\"character\":0}}}},\"newText\":\"x\"}}]," ++
        "\"documentation\":{{\"kind\":\"markdown\",\"value\":\"Prints.\"}}}}," ++
        "{{\"label\":\"mem\",\"insertText\":\"mem\"}}," ++
        "{{\"kind\":3}},{{\"label\":7}},3,{{\"label\":\"bad\",\"textEdit\":{{\"range\":1,\"newText\":\"b\"}}}}" ++
        "]}}}}", .{id});
    try testing.expectEqual(1, r.heard.items.len);
    const got = r.heard.items[0].completion;
    try testing.expectEqual(id, got.id);
    try testing.expect(got.incomplete);
    try testing.expectEqual(2, got.items.len);
    const d = got.items[0];
    try testing.expectEqualStrings("debug", d.label);
    try testing.expectEqual(3, d.kind);
    try testing.expectEqualStrings("fn", d.detail);
    try testing.expectEqualStrings("Prints.", d.doc);
    try testing.expectEqualStrings("b", d.sort);
    try testing.expectEqualStrings("debug($1)", d.text);
    try testing.expect(d.snippet);
    try testing.expectEqual(4, d.range.?.start.character);
    try testing.expectEqual(1, d.extra.len);
    try testing.expectEqualStrings("mem", got.items[1].text);
    try testing.expectEqualStrings("mem", got.items[1].filter);
    try testing.expectEqual(null, got.items[1].range);
    // A bare list; an error is an empty answer.
    const id2 = (try r.c.askCompletion(&doc, 4, null)).?;
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":[{{\"label\":\"a\"}}]}}", .{id2});
    try testing.expectEqual(1, r.heard.items[1].completion.items.len);
    try testing.expect(!r.heard.items[1].completion.incomplete);
    const id3 = (try r.c.askCompletion(&doc, 4, null)).?;
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-1,\"message\":\"no\"}}}}", .{id3});
    try testing.expectEqual(0, r.heard.items[2].completion.items.len);
}

test "replies out of order are each matched; unknown ids and string ids are ignored" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    const gpa = testing.allocator;
    try r.ready(incremental);
    var e = try @import("../Editor.zig").init(gpa, "const a = 1;\n");
    defer e.deinit();
    var doc: Doc = .{ .uri = try gpa.dupe(u8, "file:///p/a.zig"), .language = "zig" };
    defer doc.deinit(gpa);
    try r.c.didOpen(&doc, &e.buffer);
    const hover = (try r.c.ask(.hover, &doc, 6)).?;
    const def = (try r.c.ask(.definition, &doc, 6)).?;
    try r.pump();
    const asked = try r.f.named(try r.f.received(), "textDocument/hover");
    try testing.expectEqual(6, asked[0].object.get("params").?.object.get("position").?.object.get("character").?.integer);
    r.heard.clearRetainingCapacity();
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"uri\":\"file:///p/b.zig\",\"range\":{{\"start\":{{\"line\":2,\"character\":4}},\"end\":{{\"line\":2,\"character\":5}}}}}}}}", .{def});
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":\"{d}\",\"result\":null}}", .{hover}); // a string id: never ours
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":999,\"result\":null}}", .{});
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"contents\":[\"const a\",{{\"language\":\"zig\",\"value\":\"comptime_int\"}}]}}}}", .{hover});
    try testing.expectEqual(2, r.heard.items.len);
    try testing.expectEqual(def, r.heard.items[0].definition.id);
    try testing.expectEqualStrings("file:///p/b.zig", r.heard.items[0].definition.uri.?);
    try testing.expectEqual(2, r.heard.items[0].definition.range.start.line);
    try testing.expectEqual(hover, r.heard.items[1].hover.id);
    // #379 review: a MarkedString's code fenced in its language, as the
    // spec shows it; the whole Markdown (not plain).
    try testing.expectEqualStrings("const a\n\n```zig\ncomptime_int\n```", r.heard.items[1].hover.text);
    try testing.expect(!r.heard.items[1].hover.plain);
    // Plain text said so: shown as written, never read as Markdown.
    const plain = (try r.c.ask(.hover, &doc, 6)).?;
    try r.pump();
    r.heard.clearRetainingCapacity();
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"contents\":{{\"kind\":\"plaintext\",\"value\":\"**literal**\"}}}}}}", .{plain});
    try testing.expectEqualStrings("**literal**", r.heard.items[0].hover.text);
    try testing.expect(r.heard.items[0].hover.plain);
    try testing.expectEqual(.ready, r.c.state);
    // A cancelled request's reply is dropped; the server is told.
    const again = (try r.c.ask(.definition, &doc, 0)).?;
    try r.c.cancel(again);
    try r.pump();
    const cancels = try r.f.named(try r.f.received(), "$/cancelRequest");
    try testing.expectEqual(@as(i64, @intCast(again)), cancels[0].object.get("params").?.object.get("id").?.integer);
    r.heard.clearRetainingCapacity();
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":[]}}", .{again});
    try testing.expectEqual(0, r.heard.items.len);
}

test "definition replies: a list of links takes its first; null and junk are no place" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    const gpa = testing.allocator;
    try r.ready(incremental);
    var e = try @import("../Editor.zig").init(gpa, "x");
    defer e.deinit();
    var doc: Doc = .{ .uri = try gpa.dupe(u8, "file:///p/a.zig"), .language = "zig" };
    defer doc.deinit(gpa);
    try r.c.didOpen(&doc, &e.buffer);
    for ([_][]const u8{
        "[{\"targetUri\":\"file:///p/c.zig\",\"targetRange\":{\"start\":{\"line\":9,\"character\":0},\"end\":{\"line\":12,\"character\":1}},\"targetSelectionRange\":{\"start\":{\"line\":9,\"character\":4},\"end\":{\"line\":9,\"character\":7}}},{\"targetUri\":\"file:///p/d.zig\"}]",
        "null",
        "[]",
        "{\"uri\":5}",
        "{\"uri\":\"file:///p/c.zig\",\"range\":{\"start\":{\"line\":-1,\"character\":0},\"end\":{\"line\":0,\"character\":0}}}",
    }) |result| {
        const id = (try r.c.ask(.definition, &doc, 0)).?;
        r.heard.clearRetainingCapacity();
        try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ id, result });
        const d = r.heard.items[0].definition;
        if (result[0] == '[' and result.len > 2) {
            try testing.expectEqualStrings("file:///p/c.zig", d.uri.?);
            try testing.expectEqual(4, d.range.start.character);
        } else try testing.expectEqual(null, d.uri);
    }
}

test "hostile diagnostics: huge lines clamped, bad ranges skipped, unknown severities errors, too many cut" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.ready(incremental);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try body.appendSlice(testing.allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"file:///p/a.zig\",\"version\":3,\"diagnostics\":[" ++
        "{\"range\":{\"start\":{\"line\":4294967296,\"character\":0},\"end\":{\"line\":4294967297,\"character\":1}},\"message\":\"far\",\"severity\":7}," ++
        "{\"range\":{\"start\":{\"line\":0,\"character\":-1},\"end\":{\"line\":0,\"character\":1}},\"message\":\"negative\"}," ++
        "{\"message\":\"no range\"}," ++
        "{\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":1}},\"message\":\"");
    try body.appendNTimes(testing.allocator, 'm', 1 << 20);
    try body.appendSlice(testing.allocator, "\",\"severity\":2,\"source\":\"zls\"}");
    for (0..max_diagnostics + 1) |_| try body.appendSlice(testing.allocator, ",{\"range\":{\"start\":{\"line\":1,\"character\":0},\"end\":{\"line\":1,\"character\":0}},\"message\":\"x\"}");
    try body.appendSlice(testing.allocator, "]}}");
    try r.f.send(body.items);
    try r.pump();
    const d = r.heard.items[r.heard.items.len - 1].diagnostics;
    try testing.expectEqualStrings("file:///p/a.zig", d.uri);
    try testing.expectEqual(3, d.version.?);
    try testing.expectEqual(std.math.maxInt(u32), d.items[0].range.start.line);
    try testing.expectEqual(1, d.items[0].severity);
    try testing.expectEqual(2, d.items[1].severity);
    try testing.expectEqualStrings("zls", d.items[1].source);
    try testing.expectEqual(1 << 20, d.items[1].message.len); // cut by decorations
    // Of the first 10,000: two skipped.
    try testing.expectEqual(max_diagnostics - 2, d.items.len);
    try testing.expectEqual(.ready, r.c.state);
}

test "the server's requests: configuration gets a null per item, unknown methods -32601" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.ready(incremental);
    _ = try r.f.received();
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"workspace/configuration\",\"params\":{{\"items\":[{{}},{{}},{{\"section\":\"zls\"}}]}}}}", .{});
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":\"s\",\"method\":\"window/showDocument\",\"params\":{{}}}}", .{});
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"client/registerCapability\",\"params\":{{}}}}", .{});
    const msgs = try r.f.received();
    try testing.expectEqual(3, msgs.len);
    try testing.expectEqual(7, msgs[0].object.get("id").?.integer);
    const nulls = msgs[0].object.get("result").?.array.items;
    try testing.expectEqual(3, nulls.len);
    for (nulls) |n| try testing.expectEqual(std.json.Value.null, n);
    try testing.expectEqualStrings("s", msgs[1].object.get("id").?.string);
    try testing.expectEqual(-32601, msgs[1].object.get("error").?.object.get("code").?.integer);
    try testing.expectEqual(std.json.Value.null, msgs[2].object.get("result").?);
    // One result per item (70); past `max_config_items`, an error.
    for ([_]usize{ 70, max_config_items + 1 }) |n| {
        var many: std.ArrayList(u8) = .empty;
        defer many.deinit(testing.allocator);
        for (0..n) |k| try many.appendSlice(testing.allocator, if (k == 0) "{}" else ",{}");
        try r.send("{{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"workspace/configuration\",\"params\":{{\"items\":[{s}]}}}}", .{many.items});
        const got = (try r.f.received())[0].object;
        if (n == 70) try testing.expectEqual(70, got.get("result").?.array.items.len) else try testing.expectEqual(-32602, got.get("error").?.object.get("code").?.integer);
    }
}

test "plugin settings (#268): configuration answered per section from them; a change sent as didChangeConfiguration" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{\"python\":{\"analysis\":{\"typeCheckingMode\":\"strict\"}}}", .{});
    defer parsed.deinit();
    try r.c.configure(parsed.value);
    try r.ready(incremental);
    _ = try r.f.received();
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"workspace/configuration\",\"params\":{{\"items\":[{{\"section\":\"python.analysis\"}},{{\"section\":\"python.nope\"}},{{}}]}}}}", .{});
    const msgs = try r.f.received();
    const got = msgs[0].object.get("result").?.array.items;
    try testing.expectEqualStrings("strict", got[0].object.get("typeCheckingMode").?.string);
    try testing.expectEqual(std.json.Value.null, got[1]);
    try testing.expect(got[2].object.get("python") != null);
    // Changed while it runs: told.
    var changed = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{\"python\":{\"analysis\":{\"typeCheckingMode\":\"off\"}}}", .{});
    defer changed.deinit();
    try r.c.configure(changed.value);
    try r.pump();
    const told = try r.f.received();
    try testing.expectEqualStrings("workspace/didChangeConfiguration", told[0].object.get("method").?.string);
    try testing.expectEqualStrings("off", told[0].object.get("params").?.object.get("settings").?.object.get("python").?.object.get("analysis").?.object.get("typeCheckingMode").?.string);
}

test "JSON schemas (#505): settings pushed once ready; vscode/content heard (a string or [string]), answered or refused by its id; json/schemaContent" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    r.c.schemas = true;
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{\"json\":{\"validate\":{\"enable\":true}}}", .{});
    defer parsed.deinit();
    try r.c.configure(parsed.value);
    try r.ready(incremental);
    // The JSON server reads its settings only from didChangeConfiguration.
    const first = try r.f.received();
    const pushed = try r.f.named(first, "workspace/didChangeConfiguration");
    try testing.expectEqual(1, pushed.len);
    try testing.expect(pushed[0].object.get("params").?.object.get("settings").?.object.get("json") != null);
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"vscode/content\",\"params\":[\"https://example.com/s.json\"]}}", .{});
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":\"six\",\"method\":\"vscode/content\",\"params\":\"swala://schemas/config.json\"}}", .{});
    try testing.expectEqual(2, r.heard.items.len);
    const one = r.heard.items[0].content;
    try testing.expectEqualStrings("https://example.com/s.json", one.uri);
    try testing.expectEqualStrings("swala://schemas/config.json", r.heard.items[1].content.uri);
    // Not a string, too long, a control character: -32602, nothing heard.
    var long: [max_uri + 1]u8 = undefined;
    @memset(&long, 'a');
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"vscode/content\",\"params\":[3]}}", .{});
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"vscode/content\",\"params\":[\"{s}\"]}}", .{&long});
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"vscode/content\",\"params\":[\"a\\nb\"]}}", .{});
    try testing.expectEqual(2, r.heard.items.len);
    try r.c.answerContent(one.id, "{\"type\":\"object\"}");
    try r.c.refuseContent(r.heard.items[1].content.id, "Remote schemas are fetched only in a trusted folder");
    try r.c.schemaChanged("https://example.com/s.json");
    try r.pump();
    const msgs = try r.f.received();
    try testing.expectEqual(6, msgs.len);
    for (msgs[0..3], [_]i64{ 7, 8, 9 }) |m, id| {
        try testing.expectEqual(id, m.object.get("id").?.integer);
        try testing.expectEqual(-32602, m.object.get("error").?.object.get("code").?.integer);
    }
    try testing.expectEqual(5, msgs[3].object.get("id").?.integer);
    try testing.expectEqualStrings("{\"type\":\"object\"}", msgs[3].object.get("result").?.string);
    try testing.expectEqualStrings("six", msgs[4].object.get("id").?.string);
    try testing.expectEqualStrings("Remote schemas are fetched only in a trusted folder", msgs[4].object.get("error").?.object.get("message").?.string);
    try testing.expectEqualStrings("json/schemaContent", msgs[5].object.get("method").?.string);
    try testing.expectEqualStrings("https://example.com/s.json", msgs[5].object.get("params").?.array.items[0].string);
}

test "JSON schemas (#505): a server not taking swala's schemas gets -32601 for vscode/content and no settings pushed" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{\"a\":1}", .{});
    defer parsed.deinit();
    try r.c.configure(parsed.value);
    try r.ready(incremental);
    try testing.expectEqual(0, (try r.f.named(try r.f.received(), "workspace/didChangeConfiguration")).len);
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"vscode/content\",\"params\":[\"https://example.com/s.json\"]}}", .{});
    try testing.expectEqual(0, r.heard.items.len);
    try testing.expectEqual(-32601, (try r.f.received())[0].object.get("error").?.object.get("code").?.integer);
}

test "a body that isn't JSON-RPC closes the server" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    for ([_][]const u8{ "not json", "[1,2]", "{\"id\":1,\"result\":null}", "{\"jsonrpc\":\"1.0\"}" }) |bad| {
        var r: Rig = undefined;
        r.init();
        defer r.deinit();
        try r.ready(incremental);
        try r.f.send(bad);
        try r.pump();
        try testing.expectEqual(.dead, r.c.state);
        try testing.expect(!r.c.from.isOpen());
    }
}

test "a server that crashes: dead, its pipes closed" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.ready(incremental);
    r.f.closeOut();
    try r.pump();
    try testing.expectEqual(.dead, r.c.state);
    try testing.expect(!r.c.to.isOpen());
}

test "a server that stops reading is killed once too much waits" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    const gpa = testing.allocator;
    try r.ready(incremental);
    r.c.out_limit = 256 << 10;
    r.f.deaf = true;
    var e = try @import("../Editor.zig").init(gpa, &@as([4096]u8, @splat('x')));
    defer e.deinit();
    var doc: Doc = .{ .uri = try gpa.dupe(u8, "file:///p/a"), .language = "zig" };
    defer doc.deinit(gpa);
    try r.c.didOpen(&doc, &e.buffer);
    var i: usize = 0;
    while (r.c.state == .ready and i < 1000) : (i += 1) {
        try e.buffer.edit(0, &.{.{ .from = 0, .to = 4096, .text = &@as([4096]u8, @splat('y')) }});
        try r.c.didChange(&doc, &e.buffer);
    }
    try testing.expectEqual(.dead, r.c.state);
}

test "a write to a server gone (EPIPE) is a death, not swala's" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    // As in a program that left SIGPIPE as it comes (the test runner
    // handles it): the client makes it EPIPE.
    var old: linux.Sigaction = undefined;
    const dfl: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(.PIPE, &dfl, &old);
    defer _ = linux.sigaction(.PIPE, &old, null);
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    r.f.real_pipes = true; // a Linux pipe: its write raises SIGPIPE
    const gpa = testing.allocator;
    try r.ready(incremental);
    r.f.closeIn();
    var e = try @import("../Editor.zig").init(gpa, "x");
    defer e.deinit();
    var doc: Doc = .{ .uri = try gpa.dupe(u8, "file:///p/a"), .language = "zig" };
    defer doc.deinit(gpa);
    try r.c.didOpen(&doc, &e.buffer);
    try testing.expectEqual(.dead, r.c.state);
}

test "a request to a server gone (EPIPE) gives no id: nothing waits for an answer (#298 review)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    var old: linux.Sigaction = undefined;
    const dfl: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(.PIPE, &dfl, &old);
    defer _ = linux.sigaction(.PIPE, &old, null);
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    r.f.real_pipes = true; // a Linux pipe: its write raises SIGPIPE
    try r.ready("{\"capabilities\":{\"workspaceSymbolProvider\":true}}");
    r.f.closeIn();
    try testing.expectEqual(null, try r.c.askWorkspaceSymbols("x"));
    try testing.expectEqual(.dead, r.c.state);
}

test "every prefix and byte flip of a good stream from a server: no panic" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    const stream = "Content-Length: 58\r\n\r\n{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"capabilities\":{\"a\":1}}}" ++
        "Content-Length: 150\r\n\r\n{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"file:///a\",\"diagnostics\":[{\"range\":{\"start\":{\"line\":1,\"character\":2}}}]}}" ++
        "Content-Length: 98\r\n\r\n{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":[{\"uri\":\"file:///a\",\"range\":{\"start\":{\"line\":0,\"character\":0}}}]}";
    var copy: [stream.len]u8 = undefined;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (0..stream.len + 1) |n| for ([_]?u8{ null, 0x01, 0x20, 0x22, 0x5b, 0x7b, 0x80, 0xff }) |x| {
        @memcpy(&copy, stream);
        if (x) |flip| if (n < stream.len) {
            copy[n] ^= flip;
        };
        const len = if (x == null) n else stream.len;
        var c: Client = .init(testing.allocator);
        defer c.deinit();
        c.state = .starting; // no pipes: what it writes is lost (EBADF: dead)
        c.pending.put(testing.allocator, 1, .initialize) catch unreachable;
        c.pending.put(testing.allocator, 2, .definition) catch unreachable;
        var heard: std.ArrayList(Heard) = .empty;
        try c.take(arena.allocator(), copy[0..len], &heard);
        _ = arena.reset(.retain_capacity);
    };
}

fn takeAll(gpa: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var c: Client = .init(gpa);
    defer c.deinit();
    c.state = .ready;
    try c.pending.put(gpa, 2, .definition);
    var heard: std.ArrayList(Heard) = .empty;
    try c.take(arena.allocator(), "Content-Length: 150\r\n\r\n{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"file:///a\",\"diagnostics\":[{\"range\":{\"start\":{\"line\":1,\"character\":2}}}]}}", &heard);
    try c.take(arena.allocator(), "Content-Length: 98\r\n\r\n{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":[{\"uri\":\"file:///a\",\"range\":{\"start\":{\"line\":0,\"character\":0}}}]}", &heard);
    if (heard.items.len != 2) return error.TestUnexpectedResult;
}

test "out of memory anywhere while taking messages in: an error, nothing leaked" {
    try testing.checkAllAllocationFailures(testing.allocator, takeAll, .{});
}

test "a real process's stderr (#361): piped, kept in `errors` (its last words too, read as it dies), at most `max_errors`" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    std.Io.Dir.cwd().access(testing.io, "/bin/sh", .{}) catch return error.SkipZigTest;
    var c: Client = .init(testing.allocator);
    defer c.deinit();
    const Spawned = struct {
        io: std.Io,
        fn call(ctx: *anyopaque, argv: []const []const u8, _: ?*Tool) LaunchError!Pipes {
            const sp: *@This() = @ptrCast(@alignCast(ctx));
            return spawnWith(sp.io, argv, null, .pipe);
        }
    };
    var spawned: Spawned = .{ .io = testing.io };
    const launch: Launch = .{ .ctx = &spawned, .call = Spawned.call };
    // It reads `initialize`'s first line, says oops and ends.
    try c.start(launch, &.{ "/bin/sh", "-c", "echo starting >&2; read x; echo oops >&2; exit 3" }, "file:///p", null);
    try testing.expect(c.err.isOpen());
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var heard: std.ArrayList(Heard) = .empty;
    var waited: usize = 0;
    while (c.state != .dead and waited < 500) : (waited += 1) {
        c.writable();
        try c.readable(arena.allocator(), &heard);
        var ts: linux.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
        _ = linux.nanosleep(&ts, null);
    }
    try testing.expectEqual(.dead, c.state);
    try testing.expectEqualStrings("starting\noops\n", c.errors.items);
    try testing.expect(!c.err.isOpen());

    // More than `max_errors` waiting: the rest dropped until taken.
    var fds: [2]i32 = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&fds, .{ .NONBLOCK = true })));
    defer _ = linux.close(fds[1]);
    c.errors.clearRetainingCapacity();
    c.err = .{ .fd = fds[0] };
    const chunk: [4096]u8 = @splat('x');
    var put: usize = 0;
    while (put < max_errors + 8192) : (put += chunk.len) {
        _ = linux.write(fds[1], &chunk, chunk.len);
        c.readErrors();
    }
    try testing.expectEqual(max_errors, c.errors.items.len);
    c.errors.clearRetainingCapacity();
    _ = linux.write(fds[1], "y\n", 2);
    c.readErrors();
    try testing.expectEqualStrings("y\n", c.errors.items);
}

test "readErrors (#379 review): a server writing stderr without pause doesn't hold the frame: at most max_err_read a call" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var c: Client = .init(testing.allocator);
    defer c.errors.deinit(testing.allocator);
    var fds: [2]i32 = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&fds, .{ .NONBLOCK = true })));
    c.err = .{ .fd = fds[0] };
    defer c.err.close();
    defer _ = linux.close(fds[1]);
    // A pipe holding more than a call reads (F_SETPIPE_SZ).
    if (linux.errno(linux.fcntl(fds[1], 1031, 4 * max_err_read)) != .SUCCESS) return error.SkipZigTest;
    const chunk: [4096]u8 = @splat('x');
    var put: usize = 0;
    while (put < 2 * max_err_read) : (put += chunk.len) _ = linux.write(fds[1], &chunk, chunk.len);
    c.readErrors();
    // Half still waits: the next call (the next frame) takes it.
    var left: c_int = 0;
    _ = linux.ioctl(fds[0], linux.T.FIONREAD, @intFromPtr(&left));
    try testing.expectEqual(max_err_read, @as(usize, @intCast(left)));
    try testing.expect(c.err.isOpen());
}

test "a real process: its exit is heard through a Sources watch and it is reaped; a missing one says so" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // language servers: Linux only
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    std.Io.Dir.cwd().access(testing.io, "/bin/sh", .{}) catch return error.SkipZigTest;
    var c: Client = .init(testing.allocator);
    defer c.deinit();
    // The process may be gone before `initialize` is written (EPIPE):
    // its pid is kept here.
    const Spawned = struct {
        io: std.Io,
        pid: ?linux.pid_t = null,
        fn call(ctx: *anyopaque, argv: []const []const u8, _: ?*Tool) LaunchError!Pipes {
            const sp: *@This() = @ptrCast(@alignCast(ctx));
            const p = try spawn(sp.io, argv, null);
            sp.pid = p.pid;
            return p;
        }
    };
    var spawned: Spawned = .{ .io = testing.io };
    const launch: Launch = .{ .ctx = &spawned, .call = Spawned.call };
    try c.start(launch, &.{ "/bin/sh", "-c", "exit 3" }, "file:///p", null);
    const pid = spawned.pid.?;
    var sources = @import("zui").Sources.init(testing.allocator);
    defer sources.deinit();
    if (c.from.isOpen()) try sources.watchFd(c.from.fdOf(), .{ .readable = true });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var heard: std.ArrayList(Heard) = .empty;
    var waited: usize = 0;
    while (c.state != .dead and waited < 500) : (waited += 1) {
        if (sources.tick(0)) {
            const got = try sources.take(arena.allocator());
            for (got.fds) |fd| if (fd.fd == c.from.fdOf()) try c.readable(arena.allocator(), &heard);
        } else {
            var ts: linux.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
            _ = linux.nanosleep(&ts, null);
        }
    }
    try testing.expectEqual(.dead, c.state);
    var status: i32 = 0;
    try testing.expectEqual(.CHILD, linux.errno(linux.wait4(pid, &status, linux.W.NOHANG, null))); // reaped: no zombie
    try testing.expectError(error.NotFound, c.start(launch, &.{"/nonexistent/swala-no-such-server"}, "file:///p", null));
    try testing.expectEqual(.dead, c.state);
}

test "workspace edits read defensively: file operations, bad edits and too many are unsupported, never half read" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { json: []const u8, files: ?usize }{
        .{ .json = "{\"changes\":{\"file:///a\":[{\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":1}},\"newText\":\"x\"}]}}", .files = 1 },
        .{ .json = "{\"documentChanges\":[{\"kind\":\"create\",\"uri\":\"file:///b\"}]}", .files = null },
        .{ .json = "{\"documentChanges\":[{\"textDocument\":{\"uri\":\"file:///a\",\"version\":3},\"edits\":{}}]}", .files = null },
        .{ .json = "{\"changes\":{\"file:///a\":[{\"range\":{\"start\":{\"line\":-1,\"character\":0},\"end\":{\"line\":0,\"character\":1}},\"newText\":\"x\"}]}}", .files = null },
        .{ .json = "{\"changes\":{\"file:///a\":[{\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":1}},\"newText\":3}]}}", .files = null },
        .{ .json = "[]", .files = null },
        .{ .json = "{}", .files = 0 },
    };
    for (cases) |c| {
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, c.json, .{});
        const e = try workspaceEditOf(a, v);
        if (c.files) |n| {
            try testing.expect(!e.unsupported);
            try testing.expectEqual(n, e.files.len);
        } else try testing.expect(e.unsupported);
    }
    // Past `max_text_edits`, over all files.
    var big: std.ArrayList(u8) = .empty;
    try big.appendSlice(a, "{\"changes\":{\"file:///a\":[");
    for (0..max_text_edits + 1) |i| try big.appendSlice(a, if (i == 0) "{\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":0}},\"newText\":\"\"}" else ",{\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":0}},\"newText\":\"\"}");
    try big.appendSlice(a, "]}}");
    try testing.expect((try workspaceEditOf(a, try std.json.parseFromSliceLeaky(std.json.Value, a, big.items, .{}))).unsupported);
}

test "inlay hints (#298 review): a long label is cut before a character, not in it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const as: [255]u8 = @splat('a');
    const json = "[{\"position\":{\"line\":0,\"character\":0},\"label\":\"" ++ as ++ "é\"}]";
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    const hints = try inlayHintsOf(a, v);
    try testing.expectEqualStrings(&as, hints[0].label);
    const fits = try std.json.parseFromSliceLeaky(std.json.Value, a, "[{\"position\":{\"line\":0,\"character\":0},\"label\":\"é: u8\"}]", .{});
    try testing.expectEqualStrings("é: u8", (try inlayHintsOf(a, fits))[0].label);
}

test "initialize (#317): the server's name and version from serverInfo, whole characters on one line" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.c.start(r.f.launch(), &.{"fake"}, "file:///project", null);
    try r.pump();
    const init_ = (try r.f.named(try r.f.received(), "initialize"))[0];
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"capabilities\":{{}},\"serverInfo\":{{\"name\":\"zls\",\"version\":\"0.15.0\\nx\"}}}}}}", .{init_.object.get("id").?.integer});
    try testing.expectEqualStrings("zls 0.15.0", r.c.serverInfo());
}

test "$/typescriptVersion (#537): the version and where it comes from, on one line, bounded; a new initialize forgets it" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.c.start(r.f.launch(), &.{"fake"}, "file:///project", null);
    try r.pump();
    const init_ = (try r.f.named(try r.f.received(), "initialize"))[0];
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"capabilities\":{{}}}}}}", .{init_.object.get("id").?.integer});
    try testing.expect(r.c.typescriptVersion() == null);
    try r.send("{{\"jsonrpc\":\"2.0\",\"method\":\"$/typescriptVersion\",\"params\":{{\"version\":\"5.9.3\",\"source\":\"workspace\"}}}}", .{});
    const v = r.c.typescriptVersion().?;
    try testing.expectEqualStrings("5.9.3", v[0]);
    try testing.expectEqual(TsSource.workspace, v[1]);
    try r.send("{{\"jsonrpc\":\"2.0\",\"method\":\"$/typescriptVersion\",\"params\":{{\"version\":\"5.9.3\",\"source\":\"user-setting\"}}}}", .{});
    try testing.expectEqual(TsSource.user_setting, r.c.typescriptVersion().?[1]);
    // A control character ends it; an unknown source is none.
    try r.send("{{\"jsonrpc\":\"2.0\",\"method\":\"$/typescriptVersion\",\"params\":{{\"version\":\"6.0\\u001b[2J\",\"source\":\"elsewhere\"}}}}", .{});
    try testing.expectEqualStrings("6.0", r.c.typescriptVersion().?[0]);
    try testing.expectEqual(TsSource.none, r.c.typescriptVersion().?[1]);
    // Too long: cut to max_ts_version; not a string or empty: forgotten.
    try r.send("{{\"jsonrpc\":\"2.0\",\"method\":\"$/typescriptVersion\",\"params\":{{\"version\":\"{s}\",\"source\":\"bundled\"}}}}", .{@as([100]u8, @splat('9'))});
    try testing.expectEqual(max_ts_version, r.c.typescriptVersion().?[0].len);
    try r.send("{{\"jsonrpc\":\"2.0\",\"method\":\"$/typescriptVersion\",\"params\":{{\"version\":7}}}}", .{});
    try testing.expect(r.c.typescriptVersion() == null);
}

test "code lens (#570): offered with refresh; asked for a document; lenses read with their line, title, command and the lens itself; hostile ones left out" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    const gpa = testing.allocator;
    try r.c.start(r.f.launch(), &.{"fake"}, "file:///project", null);
    try r.pump();
    const init_ = (try r.f.named(try r.f.received(), "initialize"))[0];
    const offered = init_.object.get("params").?.object.get("capabilities").?.object;
    try testing.expect(offered.get("textDocument").?.object.get("codeLens").? == .object);
    try testing.expect(offered.get("workspace").?.object.get("codeLens").?.object.get("refreshSupport").?.bool);
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"capabilities\":{{\"textDocumentSync\":2,\"codeLensProvider\":{{\"resolveProvider\":true}}}}}}}}", .{init_.object.get("id").?.integer});
    try testing.expect(r.c.caps.code_lens and r.c.caps.code_lens_resolve);
    var e = try @import("../Editor.zig").init(gpa, "fn a() {}\ntest \"b\" {}\n");
    defer e.deinit();
    var doc: Doc = .{ .uri = try gpa.dupe(u8, "file:///p/a.zig"), .language = "zig" };
    defer doc.deinit(gpa);
    try r.c.didOpen(&doc, &e.buffer);
    const id = (try r.c.askCodeLens(&doc)).?;
    try r.pump();
    const asked = (try r.f.named(try r.f.received(), "textDocument/codeLens"))[0].object.get("params").?.object;
    try testing.expectEqualStrings("file:///p/a.zig", asked.get("textDocument").?.object.get("uri").?.string);
    r.heard.clearRetainingCapacity();
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":[" ++
        "{{\"range\":{{\"start\":{{\"line\":1,\"character\":0}},\"end\":{{\"line\":1,\"character\":4}}}},\"command\":{{\"title\":\"Run test\",\"command\":\"zls.run\",\"arguments\":[1]}}}}," ++
        "{{\"range\":{{\"start\":{{\"line\":0,\"character\":0}},\"end\":{{\"line\":0,\"character\":2}}}},\"data\":7}}," ++
        "{{\"range\":{{\"start\":{{\"line\":-1,\"character\":0}}}}}},{{\"command\":{{\"title\":\"no range\"}}}},3," ++
        "{{\"range\":{{\"start\":{{\"line\":0,\"character\":0}}}},\"command\":{{\"title\":5}}}}]}}", .{id});
    const got = r.heard.items[0].code_lens;
    try testing.expectEqual(id, got.id);
    try testing.expectEqual(3, got.lenses.len); // the bad title: a lens without a command
    try testing.expectEqual(1, got.lenses[0].line);
    try testing.expectEqualStrings("Run test", got.lenses[0].title);
    try testing.expect(std.mem.indexOf(u8, got.lenses[0].command, "\"zls.run\"") != null);
    try testing.expectEqual(0, got.lenses[1].line);
    try testing.expectEqualStrings("", got.lenses[1].command); // to resolve
    try testing.expect(std.mem.indexOf(u8, got.lenses[1].raw, "\"data\":7") != null);
    try testing.expectEqualStrings("", got.lenses[2].title);
    // Resolved: the lens sent back, its command read.
    const rid = (try r.c.resolveCodeLens(got.lenses[1].raw)).?;
    try r.pump();
    const sent = (try r.f.named(try r.f.received(), "codeLens/resolve"))[0].object.get("params").?.object;
    try testing.expectEqual(7, sent.get("data").?.integer);
    r.heard.clearRetainingCapacity();
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"range\":{{\"start\":{{\"line\":0,\"character\":0}}}},\"command\":{{\"title\":\"2 references\",\"command\":\"x\"}}}}}}", .{rid});
    const res = r.heard.items[0].code_lens_resolved;
    try testing.expectEqual(rid, res.id);
    try testing.expectEqualStrings("2 references", res.lens.?.title);
}

test "code lens (#570): workspace/codeLens/refresh is answered null and heard" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.ready(incremental);
    _ = try r.f.received();
    r.heard.clearRetainingCapacity();
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"workspace/codeLens/refresh\"}}", .{});
    const msgs = try r.f.received();
    try testing.expectEqual(4, msgs[0].object.get("id").?.integer);
    try testing.expectEqual(std.json.Value.null, msgs[0].object.get("result").?);
    try testing.expectEqual(Heard.code_lens_refresh, r.heard.items[0]);
}

test "code lens (#570): every prefix and byte flip of a reply reads without a crash, within max_code_lenses" {
    const recorded = "[{\"range\":{\"start\":{\"line\":1,\"character\":0}},\"command\":{\"title\":\"Run\",\"command\":\"r\",\"arguments\":[{\"a\":[1,2]}]}},{\"range\":{\"start\":{\"line\":0}},\"data\":{\"k\":\"v\"}}]";
    var buf: [recorded.len]u8 = undefined;
    for (0..recorded.len * 2) |k| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        @memcpy(&buf, recorded);
        const text = if (k < recorded.len) recorded[0..k] else blk: {
            buf[k - recorded.len] ^= 0x5a;
            break :blk &buf;
        };
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch continue;
        _ = try lensesOf(a, v);
        _ = try lensOf(a, v);
    }
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var many: std.ArrayList(u8) = .empty;
    try many.append(arena.allocator(), '[');
    for (0..max_code_lenses + 5) |k| try many.appendSlice(arena.allocator(), if (k == 0) "{\"range\":{\"start\":{\"line\":0}}}" else ",{\"range\":{\"start\":{\"line\":0}}}");
    try many.append(arena.allocator(), ']');
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), many.items, .{});
    try testing.expectEqual(max_code_lenses, (try lensesOf(arena.allocator(), v)).len);
}

test "pull diagnostics (#652): offered; asked with the previous result; full, unchanged and related reports read; a refusal and a retrigger heard" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    const gpa = testing.allocator;
    try r.c.start(r.f.launch(), &.{"fake"}, "file:///project", null);
    try r.pump();
    const init_ = (try r.f.named(try r.f.received(), "initialize"))[0];
    const offered = init_.object.get("params").?.object.get("capabilities").?.object;
    const td = offered.get("textDocument").?.object.get("diagnostic").?.object;
    try testing.expect(!td.get("dynamicRegistration").?.bool and td.get("relatedDocumentSupport").?.bool);
    try testing.expect(offered.get("workspace").?.object.get("diagnostics").?.object.get("refreshSupport").?.bool);
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"capabilities\":{{\"textDocumentSync\":2,\"diagnosticProvider\":{{\"identifier\":\"kotlin\",\"interFileDependencies\":true,\"workspaceDiagnostics\":false}}}}}}}}", .{init_.object.get("id").?.integer});
    try testing.expect(r.c.caps.diagnostic);
    var e = try @import("../Editor.zig").init(gpa, "fun a() {}\n");
    defer e.deinit();
    var doc: Doc = .{ .uri = try gpa.dupe(u8, "file:///p/a.kt"), .language = "kotlin" };
    defer doc.deinit(gpa);
    try r.c.didOpen(&doc, &e.buffer);
    const id = (try r.c.askDiagnostics(&doc, null)).?;
    try r.pump();
    const asked = (try r.f.named(try r.f.received(), "textDocument/diagnostic"))[0].object.get("params").?.object;
    try testing.expectEqualStrings("file:///p/a.kt", asked.get("textDocument").?.object.get("uri").?.string);
    try testing.expectEqualStrings("kotlin", asked.get("identifier").?.string);
    try testing.expect(asked.get("previousResultId") == null);
    r.heard.clearRetainingCapacity();
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"kind\":\"full\",\"resultId\":\"r1\",\"items\":[" ++
        "{{\"range\":{{\"start\":{{\"line\":0,\"character\":4}},\"end\":{{\"line\":0,\"character\":5}}}},\"severity\":2,\"message\":\"unused\"}},{{\"message\":\"no range\"}}]," ++
        "\"relatedDocuments\":{{\"file:///p/b.kt\":{{\"kind\":\"full\",\"items\":[{{\"range\":{{\"start\":{{\"line\":1,\"character\":0}},\"end\":{{\"line\":1,\"character\":1}}}},\"message\":\"b\"}}]}}," ++
        "\"file:///p/c.kt\":{{\"kind\":\"unchanged\",\"resultId\":\"c1\"}},\"file:///p/d.kt\":7}}}}}}", .{id});
    const got = r.heard.items[0].pulled;
    try testing.expectEqual(id, got.id);
    try testing.expect(got.full and !got.refused);
    try testing.expectEqualStrings("r1", got.result_id.?);
    try testing.expectEqual(1, got.items.len);
    try testing.expectEqual(2, got.items[0].severity);
    try testing.expectEqual(2, got.related.len);
    try testing.expectEqualStrings("file:///p/b.kt", got.related[0].uri);
    try testing.expect(got.related[0].full and got.related[0].items.len == 1);
    try testing.expect(!got.related[1].full);
    // Asked again with its result: unchanged.
    const id2 = (try r.c.askDiagnostics(&doc, "r1")).?;
    try r.pump();
    const again = (try r.f.named(try r.f.received(), "textDocument/diagnostic"))[0].object.get("params").?.object;
    try testing.expectEqualStrings("r1", again.get("previousResultId").?.string);
    r.heard.clearRetainingCapacity();
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"kind\":\"unchanged\",\"resultId\":\"r2\"}}}}", .{id2});
    const un = r.heard.items[0].pulled;
    try testing.expect(!un.full and !un.refused);
    try testing.expectEqualStrings("r2", un.result_id.?);
    // Refused, then cancelled by the server asking to be asked again.
    const id3 = (try r.c.askDiagnostics(&doc, null)).?;
    const id4 = (try r.c.askDiagnostics(&doc, null)).?;
    r.heard.clearRetainingCapacity();
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32603,\"message\":\"boom\"}}}}", .{id3});
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32802,\"message\":\"later\",\"data\":{{\"retriggerRequest\":true}}}}}}", .{id4});
    try testing.expect(r.heard.items[0].pulled.refused and !r.heard.items[0].pulled.retrigger);
    try testing.expect(r.heard.items[1].pulled.refused and r.heard.items[1].pulled.retrigger);
}

test "pull diagnostics (#652): not asked of a server without the capability; workspace/diagnostic/refresh answered null and heard" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    try r.ready(incremental);
    _ = try r.f.received();
    var doc: Doc = .{ .uri = try testing.allocator.dupe(u8, "file:///p/a.kt"), .language = "kotlin" };
    defer doc.deinit(testing.allocator);
    try testing.expectEqual(null, try r.c.askDiagnostics(&doc, null));
    r.heard.clearRetainingCapacity();
    try r.send("{{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"workspace/diagnostic/refresh\"}}", .{});
    const msgs = try r.f.received();
    try testing.expectEqual(5, msgs[0].object.get("id").?.integer);
    try testing.expectEqual(std.json.Value.null, msgs[0].object.get("result").?);
    try testing.expectEqual(Heard.diagnostic_refresh, r.heard.items[0]);
}

test "pull diagnostics (#652): every prefix and byte flip of a report reads without a crash, within max_diagnostics and max_related" {
    const recorded = "{\"kind\":\"full\",\"resultId\":\"r\",\"items\":[{\"range\":{\"start\":{\"line\":0,\"character\":1},\"end\":{\"line\":0,\"character\":2}},\"message\":\"m\",\"severity\":1}],\"relatedDocuments\":{\"file:///b\":{\"kind\":\"unchanged\",\"resultId\":\"x\"}}}";
    var buf: [recorded.len]u8 = undefined;
    for (0..recorded.len * 2) |k| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        @memcpy(&buf, recorded);
        const text = if (k < recorded.len) recorded[0..k] else blk: {
            buf[k - recorded.len] ^= 0x5a;
            break :blk &buf;
        };
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch continue;
        _ = try pulledOf(a, 1, v);
    }
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var many: std.ArrayList(u8) = .empty;
    try many.appendSlice(a, "{\"kind\":\"full\",\"items\":[],\"relatedDocuments\":{");
    for (0..max_related + 5) |k| try many.print(a, "{s}\"file:///{d}\":{{\"kind\":\"full\",\"items\":[]}}", .{ if (k == 0) "" else ",", k });
    try many.appendSlice(a, "}}");
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, many.items, .{});
    try testing.expectEqual(max_related, (try pulledOf(a, 1, v)).related.len);
}

/// The real server tests' rig (#670): `fake_tool lsp` through zui's
/// `Sources` on Windows, a Linux pipe pair elsewhere, pumped as a frame
/// would.
pub const RealRig = struct {
    sources: @import("zui").Sources,
    io: std.Io,
    clock: i64 = 0,

    fn call(ctx: *anyopaque, argv: []const []const u8, _: ?*Tool) LaunchError!Pipes {
        const r: *RealRig = @ptrCast(@alignCast(ctx));
        if (builtin.os.tag == .windows) return pipes.spawnChild(&r.sources, r.io, argv, null, .pipe);
        return spawnWith(r.io, argv, null, .pipe);
    }

    pub fn spawner(r: *RealRig) Launch {
        return .{ .ctx = r, .call = call };
    }

    /// One frame's reading and writing.
    fn round(r: *RealRig, c: *Client, a: std.mem.Allocator, h: *std.ArrayList(Heard)) !void {
        r.clock += 5;
        // Windows: zui reads the pipes (and reaps) in its tick.
        _ = r.sources.tick(r.clock);
        _ = try r.sources.take(a);
        c.writable();
        try c.readable(a, h);
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }

    /// Ticks until zui has reaped every child (Windows; nothing to wait for elsewhere).
    pub fn reaped(r: *RealRig) !void {
        if (builtin.os.tag != .windows) return;
        var rounds: usize = 0;
        while (r.sources.procs.items.len > 0 and rounds < 400) : (rounds += 1) {
            r.clock += 5;
            _ = r.sources.tick(r.clock);
            try testing.io.sleep(.fromMilliseconds(5), .awake);
        }
        try testing.expectEqual(0, r.sources.procs.items.len);
    }

    /// The first diagnostic's message for a `bytes`-long didOpen.
    fn openAndHear(r: *RealRig, c: *Client, a: std.mem.Allocator, bytes: usize) ![]const u8 {
        var heard: std.ArrayList(Heard) = .empty;
        var rounds: usize = 0;
        while (c.state != .ready and rounds < 2000) : (rounds += 1) try r.round(c, a, &heard);
        try testing.expectEqual(.ready, c.state);
        const text = try testing.allocator.alloc(u8, bytes);
        defer testing.allocator.free(text);
        @memset(text, 'x');
        var e = try @import("../Editor.zig").init(testing.allocator, text);
        defer e.deinit();
        var doc: Doc = .{ .uri = try testing.allocator.dupe(u8, "file:///p/a"), .language = "zig" };
        defer doc.deinit(testing.allocator);
        try c.didOpen(&doc, &e.buffer);
        rounds = 0;
        while (rounds < 8000) : (rounds += 1) {
            try r.round(c, a, &heard);
            for (heard.items) |h| if (h == .diagnostics) return h.diagnostics.items[0].message;
        }
        return error.TestUnexpectedResult;
    }
};

test "#670: a real server process (Linux and Windows): ready, a 1 MiB didOpen reaches it whole, its stderr kept; killed, then reaped" {
    if (builtin.os.tag != .linux and builtin.os.tag != .windows) return error.SkipZigTest;
    var r: RealRig = .{ .sources = .init(testing.allocator), .io = testing.io };
    defer r.sources.deinit();
    var c: Client = .init(testing.allocator);
    defer c.deinit();
    try c.start(r.spawner(), &.{ @import("build_options").fake_tool, "lsp" }, "file:///p", null);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // Past the 4 KiB a Windows pipe holds.
    try testing.expectEqualStrings("1048576 bytes", try r.openAndHear(&c, arena.allocator(), 1 << 20));
    c.readErrors();
    try testing.expectEqualStrings("starting\n", c.errors.items);
    c.kill();
    try testing.expectEqual(.dead, c.state);
    try r.reaped();
}

test "#670 review: a real server's 1 MiB message read whole (Linux and Windows)" {
    if (builtin.os.tag != .linux and builtin.os.tag != .windows) return error.SkipZigTest;
    var r: RealRig = .{ .sources = .init(testing.allocator), .io = testing.io };
    defer r.sources.deinit();
    var c: Client = .init(testing.allocator);
    defer c.deinit();
    try c.start(r.spawner(), &.{ @import("build_options").fake_tool, "lsp", "big" }, "file:///p", null);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const said = try r.openAndHear(&c, arena.allocator(), 10);
    // The message is cut to its bound; what matters is that the whole
    // frame came through and was read.
    try testing.expect(std.mem.startsWith(u8, said, "10 bytesyyy"));
    c.kill();
    try r.reaped();
}

test "#670: shutdown of a server that never goes (Linux and Windows): it waits at most its time, then the server is killed and reaped" {
    if (builtin.os.tag != .linux and builtin.os.tag != .windows) return error.SkipZigTest;
    var r: RealRig = .{ .sources = .init(testing.allocator), .io = testing.io };
    defer r.sources.deinit();
    var c: Client = .init(testing.allocator);
    defer c.deinit();
    try c.start(r.spawner(), &.{ @import("build_options").fake_tool, "hang" }, "file:///p", null);
    const t0 = std.Io.Clock.awake.now(testing.io);
    c.shutdown(200);
    const took = t0.durationTo(std.Io.Clock.awake.now(testing.io)).toMilliseconds();
    try testing.expectEqual(.dead, c.state);
    try testing.expect(took < 2000);
    try r.reaped();
}

test "#684 review: output to a server that never quite catches up keeps only what waits, not all it was ever sent" {
    var c: Client = .init(testing.allocator);
    defer c.deinit();
    var ends = try pipes.memoryPair(testing.allocator, 4096);
    defer ends.reads.close();
    c.to = ends.writes;
    c.state = .ready;
    const chunk: [4096]u8 = @splat('x');
    var buf: [3000]u8 = undefined;
    // Each round 4 KiB more goes out and the server reads less than that:
    // what waits grows slowly, what was written must not pile up too.
    for (0..2000) |_| {
        try c.out.appendSlice(c.gpa, &chunk);
        c.writable();
        _ = ends.reads.read(&buf) catch {};
    }
    try testing.expectEqual(.ready, c.state);
    try testing.expect(c.out.items.len < 2 * c.unwritten() + (64 << 10));
}
