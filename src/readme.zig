// SPDX-License-Identifier: MIT
//! The README and the docs under `docs/` (#52, split by topic in #276):
//! this test keeps them in step with the code. Every command
//! (`commands.zig`), every config.json setting (`config.zig`), every
//! environment variable swala reads and every default key binding
//! (`keymap.zig`) must appear in one of them, so adding one without
//! documenting it fails `zig build test`.
const std = @import("std");
const commands = @import("commands.zig");
const config = @import("config.zig");
const keymap = @import("keymap.zig");

/// The README and every doc, one after the other (build.zig's `docs`).
const readme = @embedFile("readme") ++ @embedFile("docs/install") ++ @embedFile("docs/using") ++ @embedFile("docs/editing") ++ @embedFile("docs/source-control") ++ @embedFile("docs/language-servers") ++ @embedFile("docs/running") ++ @embedFile("docs/terminal") ++ @embedFile("docs/composer") ++ @embedFile("docs/media") ++ @embedFile("docs/keys") ++
    @embedFile("docs/commands") ++ @embedFile("docs/configuring") ++ @embedFile("docs/plugins") ++ @embedFile("docs/themes") ++
    @embedFile("docs/building") ++ @embedFile("docs/troubleshooting");

/// What a name looks like in the README: `name`, in code.
fn expectNamed(name: []const u8, what: []const u8) !void {
    var buf: [128]u8 = undefined;
    const quoted = try std.fmt.bufPrint(&buf, "`{s}`", .{name});
    if (std.mem.indexOf(u8, readme, quoted) == null) {
        std.debug.print("Neither README.md nor docs/ name the {s} {s}\n", .{ what, quoted });
        return error.Undocumented;
    }
}

test "the README names every command" {
    const list = try std.json.parseFromSlice([]const struct { name: []const u8 }, std.testing.allocator, commands.list_json, .{ .ignore_unknown_fields = true });
    defer list.deinit();
    for (list.value) |c| try expectNamed(c.name, "command");
}

test "the README names every config.json setting" {
    // The terminal's size is the dotted key `terminal.font_size` (#310).
    for (config.Options.chrome_keys) |k| try expectNamed(k[1], "setting");
    for (std.meta.fieldNames(config.Options)) |name| if (!std.mem.eql(u8, name, "chrome")) try expectNamed(if (std.mem.eql(u8, name, "terminal_font_size")) "terminal.font_size" else if (std.mem.eql(u8, name, "terminal_line_height")) "terminal.line_height" else if (std.mem.eql(u8, name, "diff_layout")) "diff.layout" else if (std.mem.eql(u8, name, "panel_position")) "panel.position" else if (std.mem.eql(u8, name, "views")) "layout.views" else if (std.mem.eql(u8, name, "git_autofetch")) "git.autofetch" else if (std.mem.eql(u8, name, "explorer_git_status")) "explorer.git_status" else if (std.mem.eql(u8, name, "release_notes_show_on_update")) "release_notes.show_on_update" else if (std.mem.eql(u8, name, "save_auto")) "save.auto" else if (std.mem.eql(u8, name, "save_auto_delay_ms")) "save.auto_delay_ms" else if (std.mem.eql(u8, name, "run_save_first")) "run.save_first" else name, "setting");
    for ([_][]const u8{ "font", "theme", "terminal.font", "terminal.profiles", "terminal.default_profile", "languages", "runners", "file_types", "language_servers" }) |name| try expectNamed(name, "setting");
}

test "the README names every environment variable swala reads" {
    // swala's own; a new one (grep `SWALA_`) belongs here and there.
    for ([_][]const u8{ "SWALA_FONT", "SWALA_FONT_DISCOVERY", "SWALA_RESOLVING_ENVIRONMENT", "SWALA_LOG", "SWALA_LOG_FILE", "SWALA_SOCKET", "SWALA_STARTUP_EXIT", "SWALA_SYNTAX_BUDGET_MS", "SWALA_SYNTAX_MAX_MB" }) |name|
        try expectNamed(name, "environment variable");
}

test "the README's key table has every default binding" {
    var km = try keymap.Keymap.default(std.testing.allocator);
    defer km.deinit();
    for (km.bindings.items) |b| {
        var buf: [64]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        for (b.strokes.slice(), 0..) |st, i| try keymap.writeStroke(&w, st, i > 0);
        try expectNamed(w.buffered(), "key binding");
    }
}
