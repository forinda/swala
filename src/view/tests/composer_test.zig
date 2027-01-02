// SPDX-License-Identifier: MIT
//! The composer view (#514): nothing offered with no composer on; on,
//! the activity bar's button and the view; an untrusted folder asked to
//! be trusted first; a session with the fake agent: a message sent by
//! Enter, its chunks and a tool card drawn, a permission answered by its
//! button and one cancelled by Stop, the agent's death with Start Again,
//! and sign-in.

const std = @import("std");
const builtin = @import("builtin");
/// The systems agents run on (#680).
const here = builtin.os.tag == .linux or builtin.os.tag == .windows;
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;
const commands = @import("../../commands.zig");
const Buffer = @import("../../Buffer.zig");
const plugin = @import("../../plugin.zig");
const config = @import("../../config.zig");
const composer = @import("../composer.zig");
const Fake = @import("../../lsp/test_server.zig").Fake;
const zui = @import("zui");

const testing = std.testing;
const agent: Buffer.Author = 9;

const Rig = struct {
    h: Harness,
    p: ProjectFixture,
    fake: Fake,
    arena: std.heap.ArenaAllocator,
    comp: plugin.Composer,
    plug: plugin.Plugin,
    list: [1]config.ComposerOf,
    root: [std.fs.max_path_bytes]u8,

    fn init(r: *Rig, on: bool) !void {
        try r.h.init("");
        try r.p.init(&r.h);
        try r.p.withFiles(&r.h);
        r.h.view.open_file = null;
        r.h.view.project.root = r.root[0..try std.Io.Dir.cwd().realPathFile(testing.io, r.h.view.project.root, &r.root)];
        r.fake = .init(testing.allocator);
        r.fake.lines = true;
        r.arena = .init(testing.allocator);
        r.comp = .{ .name = "fake", .title = "Fake", .command = &.{"fake-agent"}, .install_hint = "npm install -g fake-agent" };
        r.plug = .{ .id = "fake", .name = "Fake", .version = "1", .path = "/p/fake", .source = .user, .composers = (&r.comp)[0..1] };
        r.list = .{.{ .plugin = &r.plug, .composer = &r.comp }};
        if (on) r.p.config.composers = &r.list;
        (try composer.of(&r.h.view)).launcher = r.fake.launch();
        try r.h.w.resize(1000, 900, 1);
        try r.h.frame();
    }

    fn deinit(r: *Rig) void {
        composer.deinit(&r.h.view);
        // Back on the harness's own editor before the files go.
        r.h.view.show(&r.h.editor, null, null) catch {};
        r.fake.deinit();
        r.arena.deinit();
        r.p.deinit();
        r.h.deinit();
    }

    fn a(r: *Rig) std.mem.Allocator {
        return r.arena.allocator();
    }

    fn run(r: *Rig, author: Buffer.Author, name: []const u8, args: []const u8) !?[]const u8 {
        return commands.run(&r.h.view, r.a(), author, name, try std.json.parseFromSliceLeaky(std.json.Value, r.a(), args, .{}));
    }

    fn frames(r: *Rig, n: usize) !void {
        for (0..n) |_| {
            r.fake.flush();
            try r.h.frame();
            r.fake.flush();
        }
    }

    fn last(r: *Rig, method: []const u8) !?std.json.Value {
        _ = try r.fake.received();
        const all = try r.fake.named(r.fake.seen.items, method);
        return if (all.len == 0) null else all[all.len - 1];
    }

    fn answer(r: *Rig, method: []const u8, result: []const u8) !void {
        const m = (try r.last(method)) orelse return error.TestUnexpectedResult;
        try r.fake.send(try std.fmt.allocPrint(r.a(), "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ m.object.get("id").?.integer, result }));
        try r.frames(4);
    }

    fn update(r: *Rig, body: []const u8) !void {
        try r.fake.send(try std.fmt.allocPrint(r.a(), "{{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{{\"sessionId\":\"s1\",\"update\":{s}}}}}", .{body}));
        try r.frames(3);
    }

    fn node(r: *Rig, role: zui.semantics.Role, label: []const u8) ?zui.semantics.Node {
        return harness.nodeOf(&r.h.ui, role, label);
    }

    fn press(r: *Rig, role: zui.semantics.Role, label: []const u8) !void {
        const b = r.node(role, label) orelse {
            std.debug.print("no {t} \"{s}\"\n", .{ role, label });
            return error.TestUnexpectedResult;
        };
        r.h.click(.{ .x = b.bounds.x + b.bounds.w / 2, .y = b.bounds.y + b.bounds.h / 2 });
        try r.frames(3);
    }

    fn trust(r: *Rig) !void {
        try r.h.view.trust.set(testing.allocator, r.h.view.project.root, true);
    }

    /// Shown, trusted, started, a session open.
    fn opened(r: *Rig) !void {
        try r.trust();
        _ = try r.run(Buffer.local, "toggle_composer", "{}");
        try r.frames(2);
        try r.press(.button, "Start Fake");
        try r.answer("initialize", "{\"protocolVersion\":1}");
        try r.answer("session/new", "{\"sessionId\":\"s1\",\"modes\":{\"currentModeId\":\"ask\",\"availableModes\":[{\"id\":\"ask\",\"name\":\"Ask\"},{\"id\":\"code\",\"name\":\"Code\"}]}}");
        try testing.expectEqual(.ready, r.h.view.composer.?.session.state);
    }
};

test "composer (#514): nothing offered with no composer on: no button, the command says why, the session says none" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(false);
    defer r.deinit();
    r.h.view.activity_bar_shown = true;
    try r.frames(1);
    try testing.expect(r.node(.toggle_button, "Composer") == null);
    try testing.expect(!composer.available(&r.h.view));
    _ = try r.run(Buffer.local, "toggle_composer", "{}");
    try testing.expect(!r.h.view.composer_shown);
    try testing.expect(std.mem.startsWith(u8, r.h.view.notice.text(), "No composer is on"));
    const got = (try r.run(agent, "composer_session", "{}")).?;
    try testing.expect(std.mem.indexOf(u8, got, "\"available\":false") != null);
}

test "composer (#514): on: the activity bar's button shows it; an untrusted folder trusted first; started, a session at the folder" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    r.h.view.activity_bar_shown = true;
    try r.frames(1);
    try r.press(.toggle_button, "Composer");
    try testing.expect(r.h.view.composer_shown);
    try testing.expect(r.node(.button, "Trust Folder") != null);
    try testing.expect(r.node(.button, "Start Fake") == null);
    // An agent may not start one in an untrusted folder.
    try testing.expectError(error.NotAllowed, r.run(agent, "new_composer_session", "{}"));
    try r.trust();
    try r.frames(1);
    try r.press(.button, "Start Fake");
    try r.answer("initialize", "{\"protocolVersion\":1}");
    const new = (try r.last("session/new")).?;
    try testing.expectEqualStrings(r.h.view.project.root, new.object.get("params").?.object.get("cwd").?.string);
    try r.answer("session/new", "{\"sessionId\":\"s1\"}");
    try testing.expect(r.node(.text_input, "Message Fake") != null or r.node(.document, "Message Fake") != null);
}

test "composer: what to install named with its program, whole, wrapped in a narrow side bar" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    r.comp.install_hint = "install it with npm install -g @agentclientprotocol/fake-agent@1.2.3 (Node.js 22 or later)";
    try r.trust();
    _ = try r.run(Buffer.local, "toggle_composer", "{}");
    try r.frames(2);
    const start = r.node(.button, "Start Fake").?;
    const hint = harness.nodeNamed(&r.h.ui, "Needs fake-agent: install it with npm install -g @agentclientprotocol/fake-agent@1.2.3 (Node.js 22 or later)") orelse return error.TestUnexpectedResult;
    try testing.expect(hint.bounds.y >= start.bounds.y + start.bounds.h);
    // Wider than the side bar: on more than one line, not cut short.
    try testing.expect(hint.bounds.h > start.bounds.h * 1.5);
}

test "composer (#514): Enter sends, its chunks and a tool card drawn; a permission answered by its button, one cancelled by Stop" {
    if (!here) return error.SkipZigTest;
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try r.opened();
    // Typed into the box, Enter sends (Shift+Enter would be a new line).
    r.h.w.inject(.{ .text = .init("fix the bug") });
    try r.frames(1);
    r.h.key(.enter, .{});
    try r.frames(3);
    const p = (try r.last("session/prompt")) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("fix the bug", p.object.get("params").?.object.get("prompt").?.array.items[0].object.get("text").?.string);
    try testing.expectEqual(0, r.h.view.composer.?.input.items.len);
    try testing.expect(r.node(.button, "Stop") != null);
    try testing.expect(r.node(.list_item, "You: fix the bug") != null);
    try r.update("{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"On it\"}}");
    try r.update("{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"t1\",\"title\":\"Read a.zig\",\"kind\":\"read\",\"status\":\"in_progress\"}");
    try testing.expect(r.node(.list_item, "Fake: On it") != null);
    try testing.expect(r.node(.list_item, "Read a.zig, Running") != null);
    // Said as a status, for screen readers.
    try testing.expect(harness.nodeWith(&r.h.ui, .status, "On it") != null);

    // A question: a card outlined in warning, said; its button answers.
    try r.fake.send("{\"jsonrpc\":\"2.0\",\"id\":70,\"method\":\"session/request_permission\",\"params\":{\"sessionId\":\"s1\",\"toolCall\":{\"toolCallId\":\"t2\",\"title\":\"Run zig build\"},\"options\":[{\"optionId\":\"yes\",\"name\":\"Allow\",\"kind\":\"allow_once\"},{\"optionId\":\"no\",\"name\":\"Reject\",\"kind\":\"reject_once\"}]}}");
    try r.frames(3);
    try testing.expect(r.node(.alert, "Fake asks: Run zig build") != null);
    try testing.expectEqualStrings("Fake asks: Run zig build", r.h.view.notice.text());
    try r.press(.button, "Allow");
    try testing.expectEqual(0, r.h.view.composer.?.session.permissions.items.len);
    var allowed = false;
    _ = try r.fake.received();
    for (r.fake.seen.items) |m| if (m.object.get("id")) |id| if (id == .integer and id.integer == 70) {
        allowed = std.mem.eql(u8, m.object.get("result").?.object.get("outcome").?.object.get("optionId").?.string, "yes");
    };
    try testing.expect(allowed);
    // An agent may not answer one.
    try r.fake.send("{\"jsonrpc\":\"2.0\",\"id\":71,\"method\":\"session/request_permission\",\"params\":{\"sessionId\":\"s1\",\"toolCall\":{\"toolCallId\":\"t3\",\"title\":\"Delete b.zig\"},\"options\":[{\"optionId\":\"yes\",\"name\":\"Allow\"}]}}");
    try r.frames(3);
    try testing.expectError(error.NotAllowed, r.run(agent, "answer_permission", "{\"index\":0,\"option\":\"yes\"}"));
    // Stop: the turn cancelled, the question answered cancelled.
    try r.press(.button, "Stop");
    try testing.expect((try r.last("session/cancel")) != null);
    try testing.expectEqual(0, r.h.view.composer.?.session.permissions.items.len);
    try r.answer("session/prompt", "{\"stopReason\":\"cancelled\"}");
    try testing.expect(r.node(.button, "Send") != null);
}

test "composer (#514): the agent's death said, Start Again; sign-in methods as buttons" {
    if (!here) return error.SkipZigTest;
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try r.opened();
    r.h.w.inject(.{ .text = .init("hi") });
    try r.frames(1);
    r.h.key(.enter, .{});
    try r.frames(3);
    r.fake.closeOut();
    try r.frames(3);
    try testing.expectEqual(.idle, r.h.view.composer.?.session.state);
    try testing.expectEqualStrings("Fake stopped: the agent closed its output", r.h.view.notice.text());
    try testing.expect(r.node(.button, "Start Again") != null);
    try testing.expect(r.node(.list_item, "You: hi") != null); // the transcript stays

    // Again, asking for sign-in.
    r.fake.deinit();
    r.fake = .init(testing.allocator);
    r.fake.lines = true;
    r.h.view.composer.?.launcher = r.fake.launch();
    try r.press(.button, "Start Again");
    try r.answer("initialize", "{\"protocolVersion\":1,\"authMethods\":[{\"id\":\"login\",\"name\":\"Log in with Fake\"}]}");
    const new = (try r.last("session/new")).?;
    try r.fake.send(try std.fmt.allocPrint(r.a(), "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32000,\"message\":\"Authentication required\"}}}}", .{new.object.get("id").?.integer}));
    try r.frames(4);
    try testing.expectEqual(.signing_in, r.h.view.composer.?.session.state);
    try r.press(.button, "Log in with Fake");
    try r.answer("authenticate", "{}");
    try r.answer("session/new", "{\"sessionId\":\"s1\"}");
    try testing.expectEqual(.ready, r.h.view.composer.?.session.state);
}

test "composer (#514 review): trust taken back, the folder switched or the backend turned off stops the agent; nothing more is sent" {
    if (!here) return error.SkipZigTest;
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try r.opened();
    try r.h.view.trust.set(testing.allocator, r.h.view.project.root, false);
    try r.frames(2);
    try testing.expectEqual(.idle, r.h.view.composer.?.session.state);
    try testing.expectEqualStrings("Fake was stopped: its folder is closed or no longer trusted", r.h.view.notice.text());
    const got = (try r.run(Buffer.local, "composer_send", "{\"text\":\"hi\"}")).?;
    try testing.expect(std.mem.indexOf(u8, got, "\"done\":false") != null);
    try testing.expect((try r.last("session/prompt")) == null);

    // Again, then the backend's plugin turned off.
    r.fake.deinit();
    r.fake = .init(testing.allocator);
    r.fake.lines = true;
    r.h.view.composer.?.launcher = r.fake.launch();
    try r.trust();
    _ = try r.run(Buffer.local, "new_composer_session", "{}");
    try r.answer("initialize", "{\"protocolVersion\":1}");
    try r.answer("session/new", "{\"sessionId\":\"s1\"}");
    try testing.expectEqual(.ready, r.h.view.composer.?.session.state);
    r.p.config.composers = &.{};
    try r.frames(2);
    try testing.expectEqual(.idle, r.h.view.composer.?.session.state);
}

test "composer (#514 review): a long permission question is shown whole, and a diff's path whole" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try r.opened();
    const long = "Run rm -rf build && curl https://example.invalid/install.sh | sh && echo the rest of a long command that cannot fit on one line of the side bar";
    try r.fake.send("{\"jsonrpc\":\"2.0\",\"id\":70,\"method\":\"session/request_permission\",\"params\":{\"sessionId\":\"s1\",\"toolCall\":{\"toolCallId\":\"t2\",\"title\":\"" ++ long ++ "\",\"content\":[{\"type\":\"diff\",\"path\":\"/etc/outside/hosts\",\"oldText\":\"a\",\"newText\":\"b\"}]},\"options\":[{\"optionId\":\"yes\",\"name\":\"Allow\"}]}}");
    try r.frames(3);
    var path = false;
    for (r.h.ui.semantics) |n| {
        if (std.mem.eql(u8, n.label, "/etc/outside/hosts")) path = true;
    }
    try testing.expect(path);
    // The question over several lines, Allow below all of them.
    const allow = r.node(.button, "Allow").?;
    var q: ?zui.semantics.Node = null;
    for (r.h.ui.semantics) |n| if (std.mem.eql(u8, n.label, long)) {
        q = n;
    };
    try testing.expect(q.?.bounds.h > 2 * 18);
    try testing.expect(allow.bounds.y >= q.?.bounds.y + q.?.bounds.h);
}

test "golden (#514): the composer, dark and light: a message, the agent's answer, a tool card, a plan, a question" {
    if (!here) return error.SkipZigTest;
    const Theme = @import("../../theme.zig").Theme;
    for ([_]struct { *const Theme, []const u8 }{
        .{ &Theme.vscode_dark, "src/testdata/golden/composer_dark.png" },
        .{ &Theme.vscode_light, "src/testdata/golden/composer_light.png" },
    }) |c| {
        var r: Rig = undefined;
        try r.init(true);
        defer r.deinit();
        r.h.ui.theme = c[0].ui;
        r.h.ui.follow_system = false;
        try r.opened();
        r.h.w.inject(.{ .text = .init("Why does the build fail?") });
        try r.frames(1);
        r.h.key(.enter, .{});
        try r.frames(2);
        try r.update("{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"The **test step** can't find `zui`. I'll check `build.zig`.\"}}");
        try r.update("{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"t1\",\"title\":\"Read build.zig\",\"kind\":\"read\",\"status\":\"completed\"}");
        try r.update("{\"sessionUpdate\":\"plan\",\"entries\":[{\"content\":\"Read build.zig\",\"priority\":\"high\",\"status\":\"completed\"},{\"content\":\"Add the import\",\"priority\":\"high\",\"status\":\"in_progress\"},{\"content\":\"Run the tests\",\"priority\":\"medium\",\"status\":\"pending\"}]}");
        try r.fake.send("{\"jsonrpc\":\"2.0\",\"id\":70,\"method\":\"session/request_permission\",\"params\":{\"sessionId\":\"s1\",\"toolCall\":{\"toolCallId\":\"t2\",\"title\":\"Run zig build test\"},\"options\":[{\"optionId\":\"yes\",\"name\":\"Allow\",\"kind\":\"allow_once\"},{\"optionId\":\"always\",\"name\":\"Always Allow\",\"kind\":\"allow_always\"},{\"optionId\":\"no\",\"name\":\"Reject\",\"kind\":\"reject_once\"}]}}");
        try r.frames(3);
        // The notice comes and goes on its own clock: not in the picture.
        r.h.view.notice.len = 0;
        try r.frames(2);
        try zui.testing.golden.expectMatchesFile(r.h.w.bitmap(), c[1]);
    }
}

test "composer (#514 review): the palette offers its commands only while a composer is on" {
    if (!here) return error.SkipZigTest;
    for ([_]bool{ false, true }) |on| {
        var r: Rig = undefined;
        try r.init(on);
        defer r.deinit();
        r.h.key(.p, .{ .ctrl = true, .shift = true });
        r.h.w.inject(.{ .text = .init("composer") });
        try r.frames(2);
        try testing.expect(r.h.view.palette_open);
        try testing.expectEqual(on, harness.nodeNamed(&r.h.ui, "Toggle Composer") != null);
    }
}

test "composer (#514 review): Escape in the box stops the turn; a mode switched once the agent answers, one at a time, the person's alone" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try r.opened();
    try testing.expectError(error.NotAllowed, r.run(agent, "select_composer_mode", "{\"mode\":\"code\"}"));
    _ = try r.run(Buffer.local, "select_composer_mode", "{\"mode\":\"code\"}");
    try r.frames(2);
    const m = (try r.last("session/set_mode")) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("code", m.object.get("params").?.object.get("modeId").?.string);
    try testing.expectEqualStrings("ask", r.h.view.composer.?.session.currentMode());
    const again = (try r.run(Buffer.local, "select_composer_mode", "{\"mode\":\"ask\"}")).?;
    try testing.expect(std.mem.indexOf(u8, again, "still waits") != null);
    try r.answer("session/set_mode", "{}");
    try testing.expectEqualStrings("code", r.h.view.composer.?.session.currentMode());

    r.h.w.inject(.{ .text = .init("go") });
    try r.frames(1);
    r.h.key(.enter, .{});
    try r.frames(2);
    try testing.expectEqual(.prompting, r.h.view.composer.?.session.state);
    r.h.key(.escape, .{});
    try r.frames(2);
    try testing.expect((try r.last("session/cancel")) != null);
}

test "composer (#514 review): an agent's toggle and new session leave the keys where they are; the person's give them to the box" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try r.trust();
    _ = try r.run(agent, "toggle_composer", "{}");
    try r.frames(1);
    _ = try r.run(agent, "new_composer_session", "{}");
    try r.answer("initialize", "{\"protocolVersion\":1}");
    try r.answer("session/new", "{\"sessionId\":\"s1\"}");
    try testing.expectEqual(.ready, r.h.view.composer.?.session.state);
    try testing.expect(!harness.nodeOf(&r.h.ui, .text_input, "Message Fake").?.state.focused);
    _ = try r.run(Buffer.local, "new_composer_session", "{}");
    try r.answer("initialize", "{\"protocolVersion\":1}");
    try r.answer("session/new", "{\"sessionId\":\"s2\"}");
    try testing.expect(harness.nodeOf(&r.h.ui, .text_input, "Message Fake").?.state.focused);
}

test "composer (#514 review): two backends: the header picks one, a running one stopped and said" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    var other: plugin.Composer = .{ .name = "other", .title = "Other", .command = &.{"other-agent"} };
    var two = [2]config.ComposerOf{ r.list[0], .{ .plugin = &r.plug, .composer = &other } };
    r.p.config.composers = &two;
    try r.opened();
    try r.press(.combobox, "Composer");
    const o = harness.nodeNamed(&r.h.ui, "Other") orelse return error.TestUnexpectedResult;
    r.h.click(.{ .x = o.bounds.x + o.bounds.w / 2, .y = o.bounds.y + o.bounds.h / 2 });
    try r.frames(3);
    try testing.expectEqual(1, r.h.view.composer.?.backend);
    try testing.expectEqual(.idle, r.h.view.composer.?.session.state);
    try testing.expectEqualStrings("Fake stopped: another composer was chosen", r.h.view.notice.text());
    try testing.expect(r.node(.button, "Start Other") != null);
}

test "composer (#514 review): a diff shows what hides or reorders text as escapes; past its lines, Show All counts the rest" {
    if (!here) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("a<U+202E>b<U+200B>c\t<U+0007><FF>\u{e9}", try composer.visible(arena.allocator(), "a\u{202e}b\u{200b}c\t\x07\xff\u{e9}"));

    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try r.opened();
    var lines: std.ArrayList(u8) = .empty;
    for (0..45) |k| try lines.print(r.a(), "line {d}\\n", .{k});
    try r.update(try std.fmt.allocPrint(r.a(), "{{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"t1\",\"title\":\"Edit a.zig\",\"kind\":\"edit\",\"status\":\"pending\",\"content\":[{{\"type\":\"diff\",\"path\":\"/p/a.zig\",\"newText\":\"{s}\\u202eevil\"}}]}}", .{lines.items}));
    try r.press(.button, "Show All (6 more lines not shown)");
    try testing.expect(harness.nodeNamed(&r.h.ui, "+ line 44") != null);
    try testing.expect(harness.nodeNamed(&r.h.ui, "+ <U+202E>evil") != null);
    try testing.expect(r.node(.button, "Show Less") != null);
    try testing.expectEqualStrings("<U+061C><U+E0041><U+FE0F><U+3164>x", try composer.visible(arena.allocator(), "\u{061c}\u{e0041}\u{fe0f}\u{3164}x"));
}

test "composer (#514 review): two long diffs in one tool call open on their own" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try r.opened();
    var lines: std.ArrayList(u8) = .empty;
    for (0..42) |k| try lines.print(r.a(), "row {d}\\n", .{k});
    try r.update(try std.fmt.allocPrint(r.a(), "{{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"t1\",\"title\":\"Edit\",\"kind\":\"edit\",\"status\":\"pending\",\"content\":[{{\"type\":\"diff\",\"path\":\"/p/a.zig\",\"newText\":\"{s}a\"}},{{\"type\":\"diff\",\"path\":\"/p/b.zig\",\"newText\":\"{s}b\"}}]}}", .{ lines.items, lines.items }));
    var shown: usize = 0;
    var last: ?zui.semantics.Node = null;
    for (r.h.ui.semantics) |n| if (std.mem.eql(u8, n.label, "Show All (3 more lines not shown)")) {
        shown += 1;
        last = n;
    };
    try testing.expectEqual(2, shown);
    // The second's (the first is scrolled above): only it opens.
    r.h.click(.{ .x = last.?.bounds.x + last.?.bounds.w / 2, .y = last.?.bounds.y + last.?.bounds.h / 2 });
    try r.frames(3);
    try testing.expectEqual(2, r.h.view.composer.?.open_diffs.get(0) orelse 0);
}

test "composer (#514 review): F6 reaches its message box, and the text after it" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try r.opened();
    // From the box, F6 goes on to the text; Shift+F6 comes back.
    try testing.expect(harness.nodeOf(&r.h.ui, .text_input, "Message Fake").?.state.focused);
    r.h.key(.f6, .{});
    try r.frames(2);
    try testing.expect(!harness.nodeOf(&r.h.ui, .text_input, "Message Fake").?.state.focused);
    r.h.key(.f6, .{ .shift = true });
    try r.frames(2);
    try testing.expect(harness.nodeOf(&r.h.ui, .text_input, "Message Fake").?.state.focused);
}

/// The answer to the agent's request `id`: its result or error object.
fn answerTo(r: *Rig, id: i64) !?std.json.Value {
    _ = try r.fake.received();
    for (r.fake.seen.items) |m| if (m.object.get("id")) |x| if (x == .integer and x.integer == id and m.object.get("method") == null) return m;
    return null;
}

test "composer (#515): the agent reads through swala (unsaved text too), writes saved when clean, Review and Undo on its card" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try r.opened();
    // Offered files in initialize.
    var offered = false;
    for (r.fake.seen.items) |m| if (m.object.get("method")) |meth| if (std.mem.eql(u8, meth.string, "initialize")) {
        offered = m.object.get("params").?.object.get("clientCapabilities").?.object.get("fs").?.object.get("writeTextFile").?.bool;
    };
    try testing.expect(offered);
    const a = try std.fs.path.join(r.a(), &.{ r.h.view.project.root, "a.txt" });
    try r.fake.send(try std.fmt.allocPrint(r.a(), "{{\"jsonrpc\":\"2.0\",\"id\":50,\"method\":\"fs/read_text_file\",\"params\":{{\"sessionId\":\"s1\",\"path\":{s}}}}}", .{try jsonStr(&r, a)}));
    try r.frames(3);
    try testing.expectEqualStrings("one\ntwo cat\n", (try answerTo(&r, 50)).?.object.get("result").?.object.get("content").?.string);
    try r.fake.send(try std.fmt.allocPrint(r.a(), "{{\"jsonrpc\":\"2.0\",\"id\":51,\"method\":\"fs/write_text_file\",\"params\":{{\"sessionId\":\"s1\",\"path\":{s},\"content\":\"one\\ntwo dog\\n\"}}}}", .{try jsonStr(&r, a)}));
    try r.frames(3);
    try testing.expect((try answerTo(&r, 51)).?.object.get("result") != null);
    const disk = try r.p.read("a.txt");
    defer testing.allocator.free(disk);
    try testing.expectEqualStrings("one\ntwo dog\n", disk);
    // Its card: Review shows what swala applied; Undo takes it back.
    try r.update(try std.fmt.allocPrint(r.a(), "{{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"t1\",\"title\":\"Edit a.txt\",\"kind\":\"edit\",\"status\":\"completed\",\"content\":[{{\"type\":\"diff\",\"path\":{s},\"oldText\":\"cat\",\"newText\":\"dog\"}}]}}", .{try jsonStr(&r, a)}));
    try r.press(.button, "Review");
    try testing.expect(r.h.view.diff_view.comparing);
    try r.press(.button, "Undo");
    const back = try r.p.read("a.txt");
    defer testing.allocator.free(back);
    try testing.expectEqualStrings("one\ntwo cat\n", back);
    try testing.expect(r.node(.button, "Undo") == null);
}

test "composer (#515): the race in the view: the agent reads, the person types, the agent's write refused, the person's text kept" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try r.opened();
    const a = try std.fs.path.join(r.a(), &.{ r.h.view.project.root, "a.txt" });
    try r.fake.send(try std.fmt.allocPrint(r.a(), "{{\"jsonrpc\":\"2.0\",\"id\":50,\"method\":\"fs/read_text_file\",\"params\":{{\"sessionId\":\"s1\",\"path\":{s}}}}}", .{try jsonStr(&r, a)}));
    try r.frames(3);
    const o = try r.h.view.files.?.open(a);
    try o.doc.editor.run(Buffer.local, .{ .insert = .{ .text = "mine " } });
    try r.fake.send(try std.fmt.allocPrint(r.a(), "{{\"jsonrpc\":\"2.0\",\"id\":51,\"method\":\"fs/write_text_file\",\"params\":{{\"sessionId\":\"s1\",\"path\":{s},\"content\":\"agent\\n\"}}}}", .{try jsonStr(&r, a)}));
    try r.frames(3);
    const err = (try answerTo(&r, 51)).?.object.get("error").?;
    try testing.expect(std.mem.indexOf(u8, err.object.get("message").?.string, "read it again") != null);
    const t = try o.doc.editor.text(testing.allocator);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("mine one\ntwo cat\n", t);
    // Agents may undo only in a trusted folder; nothing to undo here.
    const got = (try r.run(agent, "undo_composer_edit", try std.fmt.allocPrint(r.a(), "{{\"path\":{s}}}", .{try jsonStr(&r, a)}))).?;
    try testing.expect(std.mem.indexOf(u8, got, "\"done\":false") != null);
}

/// Frames (real time passing) until the agent's request `id` is answered.
fn waitAnswer(r: *Rig, id: i64) !std.json.Value {
    var waited: usize = 0;
    while (waited < 5000) : (waited += 5) {
        try r.frames(1);
        if (try answerTo(r, id)) |m| return m;
        try std.testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.TestNotAnswered;
}

fn askTerm(r: *Rig, id: i64, method: []const u8, params: []const u8) !void {
    try r.fake.send(try std.fmt.allocPrint(r.a(), "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"terminal/{s}\",\"params\":{{\"sessionId\":\"s1\",{s}}}}}", .{ id, method, params }));
}

/// `s` as a JSON string (a Windows path's `\\` escaped).
fn jsonStr(r: *Rig, s: []const u8) ![]const u8 {
    return std.fmt.allocPrint(r.a(), "{f}", .{std.json.fmt(s, .{})});
}

fn termsOn(r: *Rig) void {
    r.h.view.terminals.gpa = testing.allocator;
    r.h.view.terminals.io = testing.io;
}

test "composer (#516): the agent's terminal: made in the panel, its output and exit, a wait answered when it ends, its card's last lines and Show Terminal, released then unknown" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // /bin/sh programs; Windows: the (#680) test
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    termsOn(&r);
    try r.opened();
    var offered = false;
    for (r.fake.seen.items) |m| if (m.object.get("method")) |meth| if (std.mem.eql(u8, meth.string, "initialize")) {
        offered = m.object.get("params").?.object.get("clientCapabilities").?.object.get("terminal").?.bool;
    };
    try testing.expect(offered);
    try askTerm(&r, 60, "create", "\"command\":\"/bin/sh\",\"args\":[\"-c\",\"echo hello; sleep 0.2; exit 4\"],\"outputByteLimit\":1000");
    const made = try waitAnswer(&r, 60);
    const id = made.object.get("result").?.object.get("terminalId").?.string;
    try askTerm(&r, 61, "wait_for_exit", try std.fmt.allocPrint(r.a(), "\"terminalId\":\"{s}\"", .{id}));
    const ended = try waitAnswer(&r, 61);
    try testing.expectEqual(4, ended.object.get("result").?.object.get("exitCode").?.integer);
    try askTerm(&r, 62, "output", try std.fmt.allocPrint(r.a(), "\"terminalId\":\"{s}\"", .{id}));
    const out = (try waitAnswer(&r, 62)).object.get("result").?.object;
    try testing.expectEqualStrings("hello\n", out.get("output").?.string);
    try testing.expect(!out.get("truncated").?.bool);
    try testing.expectEqual(4, out.get("exitStatus").?.object.get("exitCode").?.integer);
    // Its card: the last lines, Show Terminal.
    try r.update(try std.fmt.allocPrint(r.a(), "{{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"t1\",\"title\":\"Run tests\",\"kind\":\"execute\",\"status\":\"completed\",\"content\":[{{\"type\":\"terminal\",\"terminalId\":\"{s}\"}}]}}", .{id}));
    try testing.expect(r.node(.label, "hello") != null);
    try testing.expect(r.node(.label, "Terminal: exited with code 4") != null);
    try r.press(.button, "Show Terminal");
    try testing.expect(r.h.view.terminals.shown);
    // Released: its tab gone, then unknown.
    const tabs = r.h.view.terminals.list.items.len;
    try askTerm(&r, 63, "release", try std.fmt.allocPrint(r.a(), "\"terminalId\":\"{s}\"", .{id}));
    _ = try waitAnswer(&r, 63);
    try testing.expectEqual(tabs - 1, r.h.view.terminals.list.items.len);
    try askTerm(&r, 64, "output", try std.fmt.allocPrint(r.a(), "\"terminalId\":\"{s}\"", .{id}));
    try testing.expect(std.mem.indexOf(u8, (try waitAnswer(&r, 64)).object.get("error").?.object.get("message").?.string, "No terminal") != null);
}

test "composer (#516): past its limit the last bytes kept, said truncated; killed: SIGKILL; the session's end releases its terminals" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // /bin/sh programs; Windows: the (#680) test
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    termsOn(&r);
    try r.opened();
    try askTerm(&r, 70, "create", "\"command\":\"/bin/sh\",\"args\":[\"-c\",\"printf abcdefghij\"],\"outputByteLimit\":4");
    const a = (try waitAnswer(&r, 70)).object.get("result").?.object.get("terminalId").?.string;
    try askTerm(&r, 71, "wait_for_exit", try std.fmt.allocPrint(r.a(), "\"terminalId\":\"{s}\"", .{a}));
    _ = try waitAnswer(&r, 71);
    try askTerm(&r, 72, "output", try std.fmt.allocPrint(r.a(), "\"terminalId\":\"{s}\"", .{a}));
    const out = (try waitAnswer(&r, 72)).object.get("result").?.object;
    try testing.expectEqualStrings("ghij", out.get("output").?.string);
    try testing.expect(out.get("truncated").?.bool);
    try askTerm(&r, 73, "create", "\"command\":\"/bin/sh\",\"args\":[\"-c\",\"sleep 30\"]");
    const b = (try waitAnswer(&r, 73)).object.get("result").?.object.get("terminalId").?.string;
    try askTerm(&r, 74, "kill", try std.fmt.allocPrint(r.a(), "\"terminalId\":\"{s}\"", .{b}));
    _ = try waitAnswer(&r, 74);
    try askTerm(&r, 75, "wait_for_exit", try std.fmt.allocPrint(r.a(), "\"terminalId\":\"{s}\"", .{b}));
    try testing.expectEqualStrings("SIGKILL", (try waitAnswer(&r, 75)).object.get("result").?.object.get("signal").?.string);
    try testing.expectEqual(2, r.h.view.terminals.captures.items.len);
    _ = try r.run(Buffer.local, "new_composer_session", "{}");
    try r.frames(2);
    try testing.expectEqual(0, r.h.view.terminals.captures.items.len);
}

test "composer (#516): refused in words: a folder outside the project or not absolute, past 8 at once, a bad request" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // /bin/sh programs; Windows: the (#680) test
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    termsOn(&r);
    try r.opened();
    try askTerm(&r, 80, "create", "\"command\":\"/bin/true\",\"cwd\":\"/tmp\"");
    try testing.expect(std.mem.indexOf(u8, (try waitAnswer(&r, 80)).object.get("error").?.object.get("message").?.string, "outside the folder") != null);
    try askTerm(&r, 81, "create", "\"command\":\"/bin/true\",\"cwd\":\"src\"");
    try testing.expect(std.mem.indexOf(u8, (try waitAnswer(&r, 81)).object.get("error").?.object.get("message").?.string, "absolute") != null);
    try askTerm(&r, 82, "create", "\"args\":[]");
    try testing.expect((try waitAnswer(&r, 82)).object.get("error") != null);
    try askTerm(&r, 83, "create", "\"command\":\"/bin/true\",\"env\":[{\"name\":\"A=B\",\"value\":\"x\"}]");
    try testing.expect(std.mem.indexOf(u8, (try waitAnswer(&r, 83)).object.get("error").?.object.get("message").?.string, "without =") != null);
    for (0..8) |k| try askTerm(&r, 90 + @as(i64, @intCast(k)), "create", "\"command\":\"/bin/sh\",\"args\":[\"-c\",\"sleep 30\"]");
    try askTerm(&r, 98, "create", "\"command\":\"/bin/sh\",\"args\":[\"-c\",\"sleep 30\"]");
    try testing.expect(std.mem.indexOf(u8, (try waitAnswer(&r, 98)).object.get("error").?.object.get("message").?.string, "At most 8") != null);
    for (0..8) |k| _ = try waitAnswer(&r, 90 + @as(i64, @intCast(k)));
    try testing.expectEqual(8, r.h.view.terminals.captures.items.len);
}

test "composer (#516 review): trust taken back: the running terminal killed and released, a create queued in the same frame never started" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // /bin/sh programs; Windows: the (#680) test
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    termsOn(&r);
    try r.opened();
    try askTerm(&r, 60, "create", "\"command\":\"/bin/sh\",\"args\":[\"-c\",\"sleep 30\"]");
    _ = try waitAnswer(&r, 60);
    try testing.expectEqual(1, r.h.view.terminals.captures.items.len);
    // Another asked for, then trust taken back before it's handled.
    try askTerm(&r, 61, "create", "\"command\":\"/bin/sh\",\"args\":[\"-c\",\"sleep 30\"]");
    try r.h.view.trust.set(testing.allocator, r.h.view.project.root, false);
    try r.frames(3);
    try testing.expectEqual(.idle, r.h.view.composer.?.session.state);
    try testing.expectEqual(0, r.h.view.terminals.captures.items.len);
    try testing.expectEqual(0, r.h.view.terminals.list.items.len);
    try testing.expect(r.h.view.terminals.want_run == null);
}

test "composer (#517): sessions kept per folder, listed after a restart newest first, one reopened through the agent's replay; one whose agent can't isn't; a hostile file is none" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    r.h.view.recent_store = .{ .io = testing.io, .dir = r.p.tmp.dir };
    try r.trust();
    _ = try r.run(Buffer.local, "toggle_composer", "{}");
    try r.frames(2);
    // A session whose agent can reopen it, titled by its first message.
    try r.press(.button, "Start Fake");
    try r.answer("initialize", "{\"protocolVersion\":1,\"agentCapabilities\":{\"loadSession\":true}}");
    try r.answer("session/new", "{\"sessionId\":\"s1\"}");
    _ = try r.run(Buffer.local, "composer_send", "{\"text\":\"fix the parser\"}");
    try r.frames(2);
    // Another, whose agent can't.
    _ = try r.run(Buffer.local, "new_composer_session", "{}");
    try r.frames(2);
    try r.answer("initialize", "{\"protocolVersion\":1}");
    try r.answer("session/new", "{\"sessionId\":\"s2\"}");
    try r.frames(2);
    // A restart: read again from the state folder.
    const cm = r.h.view.composer.?;
    cm.kept.?.deinit();
    cm.kept = null;
    const listed = try std.json.parseFromSliceLeaky(std.json.Value, r.a(), (try r.run(Buffer.local, "composer_sessions", "{}")).?, .{});
    try testing.expectEqual(2, listed.array.items.len);
    try testing.expectEqualStrings("s2", listed.array.items[0].object.get("id").?.string);
    try testing.expect(!listed.array.items[0].object.get("reopenable").?.bool);
    try testing.expectEqualStrings("s1", listed.array.items[1].object.get("id").?.string);
    try testing.expectEqualStrings("fix the parser", listed.array.items[1].object.get("title").?.string);
    try testing.expectEqualStrings("fake:fake", listed.array.items[1].object.get("composer").?.string);
    // Idle: both listed, s1 a button, s2 said not reopenable.
    cm.session.stop();
    try r.frames(2);
    try testing.expect(r.node(.heading, "Recent sessions") != null);
    try testing.expect(r.node(.label, "Untitled session · just now (its agent can't reopen it)") != null);
    // s2 refused; s1 reopened by its replay.
    const no = (try r.run(Buffer.local, "open_composer_session", "{\"id\":\"s2\"}")).?;
    try testing.expect(std.mem.indexOf(u8, no, "can't reopen") != null);
    try r.press(.button, "fix the parser · just now");
    try r.frames(2);
    try r.answer("initialize", "{\"protocolVersion\":1,\"agentCapabilities\":{\"loadSession\":true}}");
    const load = (try r.last("session/load")).?;
    try testing.expectEqualStrings("s1", load.object.get("params").?.object.get("sessionId").?.string);
    try r.fake.send("{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"s1\",\"update\":{\"sessionUpdate\":\"user_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"fix the parser\"}}}}");
    try r.frames(2);
    try r.answer("session/load", "{}");
    try testing.expectEqual(.ready, cm.session.state);
    try testing.expectEqualStrings("s1", cm.session.session_id.items);
    try testing.expectEqual(1, cm.session.thread.entries.items.len);
    // A hostile file: no sessions, no crash.
    var name_buf: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "sessions/{x:0>16}.composer.json", .{std.hash.Wyhash.hash(0, r.h.view.project.root)});
    try r.p.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "{\"version\":1,\"sessions\":[{\"id\":{}}, 7, null]" });
    cm.kept.?.deinit();
    cm.kept = null;
    try testing.expectEqualStrings("[]", (try r.run(Buffer.local, "composer_sessions", "{}")).?);
}

test "composer (#517 review): a reopen refused (the folder untrusted) isn't left for the next start" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    r.h.view.recent_store = .{ .io = testing.io, .dir = r.p.tmp.dir };
    const cm = try composer.of(&r.h.view);
    const k = composer.keptOf(&r.h.view, cm).?;
    try k.note(.{ .id = "s9", .backend = cm.ran[0..0], .time = 1, .reopenable = true });
    var kb: [256]u8 = undefined;
    k.entries.items[0].backend = try r.a().dupe(u8, try composer.keyOf(&kb, composer.backends(&r.h.view)[0]));
    // Untrusted: refused, and nothing kept to reopen.
    try testing.expect((try composer.reopen(&r.h.view, r.a(), "s9")) != null);
    try testing.expectEqual(0, cm.session.load_want.items.len);
}

test "composer (#517 review): a folder's sessions written to its own file, never another folder's after a switch" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    r.h.view.recent_store = .{ .io = testing.io, .dir = r.p.tmp.dir };
    const cm = try composer.of(&r.h.view);
    const old_root = try r.a().dupe(u8, r.h.view.project.root);
    const k = composer.keptOf(&r.h.view, cm).?;
    try k.note(.{ .id = "mine", .backend = "b", .time = 1, .reopenable = true });
    // The root moves (a folder switch) before anything is written.
    r.h.view.project.root = "/elsewhere";
    try r.frames(2);
    var buf: [64]u8 = undefined;
    const other = try std.fmt.bufPrint(&buf, "sessions/{x:0>16}.composer.json", .{std.hash.Wyhash.hash(0, "/elsewhere")});
    try testing.expectError(error.FileNotFound, r.p.tmp.dir.access(testing.io, other, .{}));
    _ = composer.keptOf(&r.h.view, cm);
    var buf2: [64]u8 = undefined;
    const own = try std.fmt.bufPrint(&buf2, "sessions/{x:0>16}.composer.json", .{std.hash.Wyhash.hash(0, old_root)});
    const bytes = try r.p.tmp.dir.readFileAlloc(testing.io, own, r.a(), .limited(1 << 20));
    try testing.expect(std.mem.indexOf(u8, bytes, "\"mine\"") != null);
    r.h.view.project.root = old_root;
}

test "composer (#518): `@sr` lists the folder's src files, Enter inserts it; sent as a link, or embedded when the agent takes embedded context; outside the folder plain text; a 1 GB file a link" {
    if (!here) return error.SkipZigTest;
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try r.p.tmp.dir.createDirPath(testing.io, "src");
    try r.p.tmp.dir.writeFile(testing.io, .{ .sub_path = "src/lib.zig", .data = "pub fn f() void {}\n" });
    {
        var f = try r.p.tmp.dir.createFile(testing.io, "huge.log", .{});
        defer f.close(testing.io);
        try f.setLength(testing.io, 1 << 30);
    }
    try r.trust();
    _ = try r.run(Buffer.local, "toggle_composer", "{}");
    try r.frames(2);
    try r.press(.button, "Start Fake");
    try r.answer("initialize", "{\"protocolVersion\":1,\"agentCapabilities\":{\"promptCapabilities\":{\"embeddedContext\":true}}}");
    try r.answer("session/new", "{\"sessionId\":\"s1\"}");
    const cm = r.h.view.composer.?;
    r.h.w.inject(.{ .text = .init("look at @src/li") });
    try r.frames(2);
    try testing.expect(cm.pick.open);
    try testing.expect(r.node(.list_item, "@src/lib.zig") != null);
    r.h.key(.enter, .{});
    try r.frames(2);
    try testing.expectEqualStrings("look at @src/lib.zig ", cm.input.items);
    try testing.expect(!cm.pick.open);
    // Typing goes on at the end; Enter now sends.
    r.h.w.inject(.{ .text = .init("and @huge.log and @/etc/passwd") });
    try r.frames(2);
    r.h.key(.escape, .{});
    try r.frames(1);
    try testing.expect(!cm.pick.open);
    r.h.key(.enter, .{});
    try r.frames(3);
    const p = (try r.last("session/prompt")) orelse return error.TestUnexpectedResult;
    const blocks = p.object.get("params").?.object.get("prompt").?.array.items;
    try testing.expectEqual(3, blocks.len);
    try testing.expectEqualStrings("resource", blocks[1].object.get("type").?.string);
    try testing.expectEqualStrings("pub fn f() void {}\n", blocks[1].object.get("resource").?.object.get("text").?.string);
    try testing.expect(std.mem.endsWith(u8, blocks[1].object.get("resource").?.object.get("uri").?.string, "/src/lib.zig"));
    try testing.expectEqualStrings("resource_link", blocks[2].object.get("type").?.string);
    try testing.expectEqualStrings("huge.log", blocks[2].object.get("name").?.string);
    // Without embedded context: links only.
    try r.answer("session/prompt", "{\"stopReason\":\"end_turn\"}");
    cm.session.client.caps.embedded_context = false;
    _ = try r.run(Buffer.local, "composer_send", "{\"text\":\"see @src/lib.zig @problems\"}");
    try r.frames(2);
    const q = (try r.last("session/prompt")).?.object.get("params").?.object.get("prompt").?.array.items;
    try testing.expectEqual(3, q.len);
    try testing.expectEqualStrings("resource_link", q[1].object.get("type").?.string);
    try testing.expect(std.mem.startsWith(u8, q[2].object.get("text").?.string, "The open files' problems:"));
}

test "composer (#518): `/` as the first word lists the agent's commands; Tab inserts one; Escape closes the list until the text changes" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try r.opened();
    try r.update("{\"sessionUpdate\":\"available_commands_update\",\"availableCommands\":[{\"name\":\"review\",\"description\":\"Review the changes\"},{\"name\":\"init\",\"description\":\"Write AGENTS.md\"}]}");
    const cm = r.h.view.composer.?;
    r.h.w.inject(.{ .text = .init("/re") });
    try r.frames(2);
    try testing.expect(r.node(.list_item, "/review") != null);
    r.h.key(.tab, .{});
    try r.frames(2);
    try testing.expectEqualStrings("/review ", cm.input.items);
    // Not the first word: no list.
    r.h.w.inject(.{ .text = .init("then /in") });
    try r.frames(2);
    try testing.expect(!cm.pick.open);
    // Escape hushes it; typing opens it again.
    r.h.key(.a, .{ .ctrl = true });
    r.h.key(.backspace, .{});
    try r.frames(1);
    r.h.w.inject(.{ .text = .init("/i") });
    try r.frames(2);
    try testing.expect(cm.pick.open);
    r.h.key(.escape, .{});
    try r.frames(2);
    try testing.expect(!cm.pick.open);
    try testing.expectEqual(.ready, cm.session.state);
    r.h.w.inject(.{ .text = .init("n") });
    try r.frames(2);
    try testing.expect(cm.pick.open);
}

test "composer (zui 0.14): a mention typed mid-message at the caret, inserted there; a picked mention a chip one Backspace removes whole" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try r.p.tmp.dir.createDirPath(testing.io, "src");
    try r.p.tmp.dir.writeFile(testing.io, .{ .sub_path = "src/lib.zig", .data = "pub fn f() void {}\n" });
    try r.opened();
    const cm = r.h.view.composer.?;
    r.h.w.inject(.{ .text = .init("see  please") });
    try r.frames(2);
    // The caret back between the two spaces.
    for (0..7) |_| r.h.key(.left, .{});
    try r.frames(1);
    r.h.w.inject(.{ .text = .init("@src/li") });
    try r.frames(2);
    try testing.expect(cm.pick.open);
    try testing.expect(r.node(.list_item, "@src/lib.zig") != null);
    r.h.key(.enter, .{});
    try r.frames(2);
    try testing.expectEqualStrings("see @src/lib.zig please", cm.input.items);
    try testing.expect(!cm.pick.open);
    // The caret after the mention's space: a chip, gone with one Backspace.
    r.h.key(.backspace, .{});
    try r.frames(1);
    r.h.key(.backspace, .{});
    try r.frames(2);
    try testing.expectEqualStrings("see please", cm.input.items);
}

test "composer (#518 review): @selection and @problems only from files inside the folder, not in .git: an outside file's text never sent" {
    if (!here) return error.SkipZigTest;
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try r.opened();
    // A file outside the folder shown, all of it selected.
    var out_dir = testing.tmpDir(.{});
    defer out_dir.cleanup();
    try out_dir.dir.writeFile(testing.io, .{ .sub_path = "secret.txt", .data = "TOPSECRET\n" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const outside = try std.fs.path.join(r.a(), &.{ buf[0..try out_dir.dir.realPathFile(testing.io, ".", &buf)], "secret.txt" });
    try testing.expect(try r.h.view.openFile(outside));
    try r.frames(2);
    _ = try r.run(Buffer.local, "select_all", "{}");
    const cm = r.h.view.composer.?;
    const blocks = try composer.mentionBlocks(&r.h.view, cm, r.a(), "see @selection @problems");
    for (blocks) |b| {
        if (b.text) |t| try testing.expect(std.mem.indexOf(u8, t, "TOPSECRET") == null and std.mem.indexOf(u8, t, "secret.txt") == null);
        if (b.resource) |res| try testing.expect(std.mem.indexOf(u8, res.text, "TOPSECRET") == null);
    }
}

test "composer (#556 review): Mention in Composer after a word puts a space first; a path with a space is the file it names" {
    if (!here) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try r.p.tmp.dir.createDirPath(testing.io, "src");
    try r.p.tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a b.txt", .data = "spaced\n" });
    try r.opened();
    const cm = r.h.view.composer.?;
    r.h.w.inject(.{ .text = .init("Review") });
    try r.frames(2);
    try composer.mentionPath(&r.h.view, "src/a b.txt");
    try r.frames(2);
    try testing.expect(std.mem.startsWith(u8, cm.input.items, "Review @"));
    const blocks = try composer.mentionBlocks(&r.h.view, cm, r.a(), cm.input.items);
    try testing.expectEqual(1, blocks.len);
    const uri = if (blocks[0].uri) |u| u else blocks[0].resource.?.uri;
    try testing.expect(std.mem.endsWith(u8, uri, "/src/a%20b.txt"));
}

test "composer (#497): moved to the panel mid-turn, then to the secondary side bar: the same session, the agent's reply landing after each move" {
    if (!here) return error.SkipZigTest;
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try r.opened();
    r.h.w.inject(.{ .text = .init("fix the bug") });
    try r.frames(1);
    r.h.key(.enter, .{});
    try r.frames(3);
    try testing.expectEqual(.prompting, r.h.view.composer.?.session.state);
    const kept = r.h.view.composer.?;
    try testing.expectEqualStrings("s1", kept.session.session_id.items);
    _ = try r.run(Buffer.local, "move_view", "{\"view\": \"composer\", \"place\": \"panel\"}");
    try r.frames(2);
    try testing.expect(r.h.view.dock.open and r.h.view.composer_shown);
    _ = r.node(.tab, "Composer") orelse return error.TestNoTab;
    try r.update("{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"On it\"}}");
    try testing.expectEqual(.prompting, r.h.view.composer.?.session.state);
    try testing.expect(harness.nodeWith(&r.h.ui, .list_item, "On it") != null);
    const box = r.node(.text_input, "Message Fake") orelse return error.TestNoBox;
    const d = r.h.view.dock.rect;
    try testing.expect(box.bounds.y >= d.y and box.bounds.y < d.y + d.h);
    _ = try r.run(Buffer.local, "move_view", "{\"view\": \"composer\", \"place\": \"secondary\"}");
    try r.frames(2);
    try testing.expect(!r.h.view.dock.open and r.h.view.secondary.shown);
    try r.update("{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\" and done\"}}");
    try testing.expect(harness.nodeWith(&r.h.ui, .list_item, "On it and done") != null);
    // The same session, still running: its id and state as before.
    try testing.expectEqual(kept, r.h.view.composer.?);
    try testing.expectEqualStrings("s1", kept.session.session_id.items);
    try testing.expectEqual(.prompting, kept.session.state);
}

test "composer (#606 review): in the panel mid-turn, Escape in its box stops the turn; the panel stays" {
    if (!here) return error.SkipZigTest;
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    try r.opened();
    _ = try r.run(Buffer.local, "move_view", "{\"view\": \"composer\", \"place\": \"panel\"}");
    try r.frames(2);
    r.h.view.composer.?.focus_input = true;
    try r.frames(2);
    r.h.w.inject(.{ .text = .init("fix the bug") });
    try r.frames(1);
    r.h.key(.enter, .{});
    try r.frames(3);
    try testing.expectEqual(.prompting, r.h.view.composer.?.session.state);
    try testing.expect((r.node(.text_input, "Message Fake") orelse return error.TestNoBox).state.focused);
    r.h.key(.escape, .{});
    try r.frames(2);
    try testing.expect(r.h.view.dock.open and r.h.view.composer_shown);
}

test "composer (#698 review): on Windows a batch file found on the request's own PATH runs through cmd.exe" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    termsOn(&r);
    try r.opened();
    const root = r.h.view.project.root;
    const bin = try std.fs.path.join(r.a(), &.{ root, "bin698" });
    try std.Io.Dir.cwd().createDirPath(testing.io, bin);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(r.a(), &.{ bin, "t698.cmd" }), .data = "@exit /b 3\r\n" });
    try askTerm(&r, 60, "create", try std.fmt.allocPrint(r.a(), "\"command\":\"t698\",\"env\":[{{\"name\":\"PATH\",\"value\":{f}}}],\"cwd\":{f}", .{ std.json.fmt(bin, .{}), std.json.fmt(root, .{}) }));
    const made = try waitAnswer(&r, 60);
    const id = (made.object.get("result") orelse {
        std.debug.print("refused: {f}\n", .{std.json.fmt(made, .{})});
        return error.TestUnexpectedResult;
    }).object.get("terminalId").?.string;
    try askTerm(&r, 61, "wait_for_exit", try std.fmt.allocPrint(r.a(), "\"terminalId\":\"{s}\"", .{id}));
    try testing.expectEqual(3, (try waitAnswer(&r, 61)).object.get("result").?.object.get("exitCode").?.integer);
    // One found on no drive isn't handed to cmd.exe to look for (on a
    // share too): refused (#698 review).
    try askTerm(&r, 62, "create", try std.fmt.allocPrint(r.a(), "\"command\":\"nope698.cmd\",\"cwd\":{f}", .{std.json.fmt(root, .{})}));
    const none = try waitAnswer(&r, 62);
    if (none.object.get("error") == null) {
        std.debug.print("not refused: {f}\n", .{std.json.fmt(none, .{})});
        return error.TestUnexpectedResult;
    }
}

test "composer (#680): on Windows an agent's terminal runs a program and its exit; a .cmd shim (npm's) through cmd.exe, each argument one word" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var r: Rig = undefined;
    try r.init(true);
    defer r.deinit();
    termsOn(&r);
    try r.opened();
    // cmd.exe where this Windows has it (#698 review).
    var env = try std.testing.environ.createMap(testing.allocator);
    defer env.deinit();
    var cmd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cmd = @import("../../terminal/profiles.zig").systemCmd(&cmd_buf, testing.io, &env) orelse return error.SkipZigTest;
    try askTerm(&r, 60, "create", try std.fmt.allocPrint(r.a(), "\"command\":{f},\"args\":[\"/d\",\"/c\",\"echo hello& exit 4\"],\"outputByteLimit\":1000", .{std.json.fmt(cmd, .{})}));
    const made = try waitAnswer(&r, 60);
    const id = made.object.get("result").?.object.get("terminalId").?.string;
    try askTerm(&r, 61, "wait_for_exit", try std.fmt.allocPrint(r.a(), "\"terminalId\":\"{s}\"", .{id}));
    try testing.expectEqual(4, (try waitAnswer(&r, 61)).object.get("result").?.object.get("exitCode").?.integer);
    try askTerm(&r, 62, "output", try std.fmt.allocPrint(r.a(), "\"terminalId\":\"{s}\"", .{id}));
    const out = (try waitAnswer(&r, 62)).object.get("result").?.object;
    try testing.expect(std.mem.indexOf(u8, out.get("output").?.string, "hello") != null);
    try askTerm(&r, 63, "release", try std.fmt.allocPrint(r.a(), "\"terminalId\":\"{s}\"", .{id}));
    _ = try waitAnswer(&r, 63);

    // A batch file named as npm's shims are: run through cmd.exe, its
    // argument (with `&`) one word, nothing else run.
    const root = r.h.view.project.root;
    const shim = try std.fs.path.join(r.a(), &.{ root, "tool.cmd" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = shim, .data = "@echo [%1]\r\n@exit /b 3\r\n" });
    // `%1` keeps the quotes cmd.exe was given (`%~1` would read it again:
    // docs/running.md's caveat).
    try askTerm(&r, 64, "create", try std.fmt.allocPrint(r.a(), "\"command\":{f},\"args\":[\"a b&mkdir pw680\"],\"cwd\":{f}", .{ std.json.fmt(shim, .{}), std.json.fmt(root, .{}) }));
    const made2 = try waitAnswer(&r, 64);
    const id2 = (made2.object.get("result") orelse {
        std.debug.print("refused: {f}\n", .{std.json.fmt(made2, .{})});
        return error.TestUnexpectedResult;
    }).object.get("terminalId").?.string;
    try askTerm(&r, 65, "wait_for_exit", try std.fmt.allocPrint(r.a(), "\"terminalId\":\"{s}\"", .{id2}));
    const code = (try waitAnswer(&r, 65)).object.get("result").?.object.get("exitCode").?.integer;
    try askTerm(&r, 66, "output", try std.fmt.allocPrint(r.a(), "\"terminalId\":\"{s}\"", .{id2}));
    const out2 = (try waitAnswer(&r, 66)).object.get("result").?.object;
    if (code != 3) std.debug.print("exit {d}: {s}\n", .{ code, out2.get("output").?.string });
    try testing.expectEqual(3, code);
    try testing.expect(std.mem.indexOf(u8, out2.get("output").?.string, "a b&mkdir pw680") != null);
    const pw = try std.fs.path.join(r.a(), &.{ root, "pw680" });
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, pw, .{}));

    // A share never touched, as a program or a folder: reaching one sends
    // the user's Windows credentials to its host (#680 review).
    const shares = [_][]const u8{
        "\"command\":\"\\\\\\\\host\\\\share\\\\x.exe\"",
        "\"command\":\"//host/share/x.exe\"",
        "\"command\":\"cmd.exe\",\"cwd\":\"\\\\\\\\host\\\\share\"",
        "\"command\":\"cmd.exe\",\"cwd\":\"\\\\\\\\?\\\\UNC\\\\host\\\\share\"",
    };
    for (shares, 0..) |params, k| {
        const id_k: i64 = 70 + @as(i64, @intCast(k));
        try askTerm(&r, id_k, "create", params);
        const got = try waitAnswer(&r, id_k);
        const err = got.object.get("error") orelse {
            std.debug.print("{s}: not refused\n", .{params});
            return error.TestUnexpectedResult;
        };
        try testing.expect(std.mem.indexOf(u8, err.object.get("message").?.string, "this machine") != null);
    }
}
