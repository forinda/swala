// SPDX-License-Identifier: MIT
//! The composer (#482's area; #514, E15 #508): the side bar's agent
//! shown, a session started, a message sent, a turn stopped, a
//! permission question answered (the person's alone), its mode picked,
//! and its session read. Offered by the palette, the menus and the
//! activity bar only while a plugin's composer is on (`Spec.shown`).

const std = @import("std");
const spec = @import("spec.zig");
const Spec = spec.Spec;
const Call = spec.Call;
const Error = spec.Error;
const View = @import("../view.zig").View;
const composer = @import("../view/composer.zig");
const Buffer = @import("../Buffer.zig");

fn on(v: *const View) bool {
    return composer.available(v);
}

pub const commands = [_]Spec{
    .{
        .name = "toggle_composer",
        .title = "Toggle Composer",
        .description = "Show the composer in the side bar (an agent that reads, edits and runs code in the folder at your request), or hide it.",
        .run = spec.simple(toggle),
        .keys = &.{"ctrl+alt+i"},
        .in_fields = true,
        .redraw = true,
        .shown = on,
    },
    .{
        .name = "new_composer_session",
        .title = "New Composer Session",
        .description = "Start the composer's agent afresh in the folder (a trusted one): the transcript starts over.",
        .run = newSession,
        // It starts a program: the person's, or an agent's in a trusted
        // folder.
        .who = .trusted_folder,
        .redraw = true,
        .shown = on,
    },
    .{
        .name = "composer_send",
        .title = null,
        .description = "Send `text` to the composer's agent as a message (the session open, no turn running). Answers composer_session.",
        .args = spec.schema(struct { text: []const u8 }),
        .run = send,
        .who = .trusted_folder,
        .action = false,
    },
    .{
        .name = "cancel_composer",
        .title = "Stop Composer",
        .description = "Stop the composer's turn running: the questions it waits on answered as cancelled.",
        .run = spec.simple(cancel),
        .redraw = true,
        .shown = on,
    },
    .{
        .name = "answer_permission",
        .title = null,
        .description = "Answer the composer's permission question `index` (from 0, as composer_session lists them) with its option `option` (an optionId). The person's alone: an agent answering another's question would let it do anything.",
        .args = spec.schema(struct { index: u32, option: []const u8 }),
        .run = answer,
        .who = .person,
        .action = false,
    },
    .{
        .name = "select_composer_mode",
        .title = null,
        .description = "Switch the composer's agent to its mode `mode` (an id composer_session lists); the switch made once the agent answers. The person's alone: a mode can let the agent act without asking.",
        .args = spec.schema(struct { mode: []const u8 }),
        .run = selectMode,
        .who = .person,
        .action = false,
    },
    .{
        .name = "undo_composer_edit",
        .title = null,
        .description = "Take back the composer's last write to `path` (absolute, as the agent wrote it): one undo of that file's change by the agent, saved when the file had no unsaved edits. Refused when someone edited it since.",
        .args = spec.schema(struct { path: []const u8 }),
        .run = undoEdit,
        .who = .trusted_folder,
        .action = false,
    },
    .{
        .name = "review_composer_edit",
        .title = null,
        .description = "Show the file the composer wrote at `path` and, beside what was there, what swala applied (not what the agent says it did).",
        .args = spec.schema(struct { path: []const u8 }),
        .run = reviewEdit,
        .action = false,
    },
    .{
        .name = "composer_sessions",
        .title = null,
        .description = "The folder's composer sessions, newest first, as JSON: each one's id, composer, title (from its first message), when it began (seconds since 1970) and whether its agent can reopen it.",
        .run = sessions,
        .action = false,
        .shown = on,
    },
    .{
        .name = "open_composer_session",
        .title = null,
        .description = "Reopen the folder's composer session `id` in its composer (a trusted folder's): the agent replays it into the transcript. The session running is stopped first.",
        .args = spec.schema(struct { id: []const u8 }),
        .run = openSession,
        .who = .trusted_folder,
        .action = false,
        .shown = on,
    },
    .{
        .name = "composer_session",
        .title = null,
        .description = "The composer as JSON: whether one is on, the backends, the session's state (and why it ended), its mode and modes, the transcript (each entry's kind and text, or a tool call's title and status) and the permission questions waiting.",
        .run = session,
        .action = false,
    },
};

fn toggle(v: *View) Error!void {
    try composer.toggle(v);
}

fn cancel(v: *View) Error!void {
    const c = v.composer orelse return;
    try c.session.cancel();
}

fn refusal(c: Call, why: []const u8) Error!?[]const u8 {
    return try std.fmt.allocPrint(c.arena, "{f}", .{std.json.fmt(.{ .done = false, .why = why }, .{})});
}

fn text(c: Call, key: []const u8) Error![]const u8 {
    const x = c.args.get(key) orelse return error.BadArguments;
    if (x != .string) return error.BadArguments;
    return x.string;
}

fn newSession(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 0) return error.BadArguments;
    if (!composer.available(v)) return refusal(c, "No composer is on");
    const cm = try composer.of(v);
    cm.session.stop();
    const why = try composer.start(v, c.arena);
    // An agent's start leaves the keys where they are.
    if (c.author != Buffer.local) spec.keepKeys(v);
    if (why) |y| return refusal(c, y);
    return try composer.json(v, c.arena);
}

fn send(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 1) return error.BadArguments;
    const t = try text(c, "text");
    if (!composer.available(v)) return refusal(c, "No composer is on");
    if (try composer.send(v, c.arena, t)) |why| return refusal(c, why);
    return try composer.json(v, c.arena);
}

fn answer(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 2) return error.BadArguments;
    const i = c.args.get("index") orelse return error.BadArguments;
    if (i != .integer or i.integer < 0) return error.BadArguments;
    const cm = v.composer orelse return refusal(c, "No question is waiting");
    cm.session.answerPermission(@intCast(i.integer), try text(c, "option")) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotFound => refusal(c, "No such question or option"),
    };
    return try composer.json(v, c.arena);
}

fn selectMode(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 1) return error.BadArguments;
    const cm = v.composer orelse return refusal(c, "No composer session");
    cm.session.setMode(try text(c, "mode")) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotReady => refusal(c, "No session open, or a switch still waits for its answer"),
        error.NotFound => refusal(c, "The agent has no such mode"),
    };
    return try composer.json(v, c.arena);
}

fn undoEdit(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 1) return error.BadArguments;
    if (try composer.undoWrite(v, c.arena, try text(c, "path"))) |why| return refusal(c, why);
    return try composer.json(v, c.arena);
}

fn reviewEdit(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 1) return error.BadArguments;
    if (try composer.review(v, try text(c, "path"))) |why| return refusal(c, why);
    if (c.author != Buffer.local) spec.keepKeys(v);
    return try composer.json(v, c.arena);
}

fn sessions(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 0) return error.BadArguments;
    const cm = try composer.of(v);
    const k = composer.keptOf(v, cm) orelse return try c.arena.dupe(u8, "[]");
    // The composer as `plugin:name`, not its NUL-joined key.
    const E = struct { id: []const u8, composer: []const u8, title: []const u8, time: i64, reopenable: bool };
    const list = try c.arena.alloc(E, k.entries.items.len);
    for (k.entries.items, list) |e, *o| o.* = .{ .id = e.id, .composer = try std.mem.replaceOwned(u8, c.arena, e.backend, "\x00", ":"), .title = e.title, .time = e.time, .reopenable = e.reopenable };
    var out: std.Io.Writer.Allocating = .init(c.arena);
    std.json.Stringify.value(list, .{}, &out.writer) catch return error.OutOfMemory;
    return out.written();
}

fn openSession(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 1) return error.BadArguments;
    if (!composer.available(v)) return refusal(c, "No composer is on");
    const why = try composer.reopen(v, c.arena, try text(c, "id"));
    if (c.author != Buffer.local) spec.keepKeys(v);
    if (why) |y| return refusal(c, y);
    return try composer.json(v, c.arena);
}

fn session(v: *View, c: Call) Error!?[]const u8 {
    if (c.args.count() != 0) return error.BadArguments;
    return try composer.json(v, c.arena);
}
