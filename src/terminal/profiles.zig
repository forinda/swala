// SPDX-License-Identifier: MIT

//! Terminal profiles (#311): the programs a new terminal can run.
//! config.json's `terminal.profiles` when it sets any, else the shells
//! `/etc/shells` lists that are there (shells(5)), or on Windows (#671)
//! PowerShell, Windows PowerShell, Command Prompt and Git Bash where
//! they are, offered and never written into config.json; and a
//! profile's program found: an absolute path as it is, else a name on
//! the terminals' `PATH`.
//!
//! Spec: https://man7.org/linux/man-pages/man5/shells.5.html,
//! https://code.visualstudio.com/docs/terminal/profiles

const std = @import("std");
const config = @import("../config.zig");
const env_probe = @import("../env_probe.zig");

pub const Profile = config.Profile;

/// Most bytes of `/etc/shells` read.
const max_shells = 64 * 1024;
/// Most shells offered.
pub const max_detected = 16;

/// The shells `etc/shells` under `root` lists that are programs there,
/// one per name (the first listed: `/bin/bash` over `/usr/bin/bash`),
/// those that refuse a login (`nologin`, `false`) left out; in `a`.
pub fn detect(a: std.mem.Allocator, io: std.Io, root: std.Io.Dir) error{OutOfMemory}![]const Profile {
    const text = root.readFileAlloc(io, "etc/shells", a, .limited(max_shells)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    var out: std.ArrayList(Profile) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        if (out.items.len == max_detected) break;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#' or !std.fs.path.isAbsolute(line)) continue;
        const name = std.fs.path.basename(line);
        if (std.mem.eql(u8, name, "nologin") or std.mem.eql(u8, name, "false")) continue;
        for (out.items) |p| {
            if (std.mem.eql(u8, p.name, name)) break;
        } else if (isProgram(io, line)) try out.append(a, .{ .name = name, .path = line });
    }
    return out.items;
}

/// The shells swala knows on Windows (#671), where they are under
/// `env`'s `SystemRoot`, `ProgramFiles`, `COMSPEC` and `PATH`:
/// PowerShell (`pwsh.exe` on PATH, else PowerShell 7's own folder),
/// Windows PowerShell, Command Prompt (`COMSPEC` when absolute, else
/// System32's `cmd.exe`), Git Bash (`--login -i`); in `a`. Paths joined
/// with this system's separator, so the tests run anywhere.
// ponytail: no WSL profile: `wsl.exe` is there with no distribution
// installed; `wsl -l -q` would tell.
pub fn detectWindows(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) error{OutOfMemory}![]const Profile {
    var out: std.ArrayList(Profile) = .empty;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (pwsh(&buf, io, env)) |p| try out.append(a, .{ .name = "PowerShell", .path = try a.dupe(u8, p) });
    if (under(&buf, env, "SystemRoot", &.{ "System32", "WindowsPowerShell", "v1.0", "powershell.exe" })) |p| if (isProgram(io, p))
        try out.append(a, .{ .name = "Windows PowerShell", .path = try a.dupe(u8, p) });
    if (commandPrompt(&buf, io, env)) |p| try out.append(a, .{ .name = "Command Prompt", .path = try a.dupe(u8, p) });
    if (under(&buf, env, "ProgramFiles", &.{ "Git", "bin", "bash.exe" })) |p| if (isProgram(io, p)) {
        const args = try a.alloc([]const u8, 2);
        args[0] = "--login";
        args[1] = "-i";
        try out.append(a, .{ .name = "Git Bash", .path = try a.dupe(u8, p), .args = args });
    };
    return out.items;
}

/// A Windows shell's program named as its profile is ("Command Prompt"
/// for cmd.exe), else its file's name.
pub fn windowsName(path: []const u8) []const u8 {
    const base = std.fs.path.basenameWindows(path);
    const names = [_][2][]const u8{ .{ "pwsh.exe", "PowerShell" }, .{ "powershell.exe", "Windows PowerShell" }, .{ "cmd.exe", "Command Prompt" }, .{ "bash.exe", "Git Bash" } };
    for (names) |n| if (std.ascii.eqlIgnoreCase(base, n[0])) return n[1];
    return base;
}

test "#671 review: the default Windows shell's tab named as its profile" {
    try std.testing.expectEqualStrings("Command Prompt", windowsName("C:\\Windows\\System32\\CMD.EXE"));
    try std.testing.expectEqualStrings("PowerShell", windowsName("C:\\Program Files\\PowerShell\\7\\pwsh.exe"));
    try std.testing.expectEqualStrings("nu.exe", windowsName("C:\\bin\\nu.exe"));
}

/// The shell a terminal runs on Windows with no profile chosen (#671):
/// PowerShell, else Windows PowerShell, else Command Prompt; null when
/// none is there. In `buf`.
pub fn windowsShell(buf: []u8, io: std.Io, env: *const std.process.Environ.Map) ?[]const u8 {
    if (pwsh(buf, io, env)) |p| return p;
    if (under(buf, env, "SystemRoot", &.{ "System32", "WindowsPowerShell", "v1.0", "powershell.exe" })) |p| if (isProgram(io, p)) return p;
    return commandPrompt(buf, io, env);
}

fn pwsh(buf: []u8, io: std.Io, env: *const std.process.Environ.Map) ?[]const u8 {
    const found = env_probe.which(buf, io, env, "pwsh.exe");
    if (std.fs.path.isAbsolute(found) and isProgram(io, found)) return found;
    const p = under(buf, env, "ProgramFiles", &.{ "PowerShell", "7", "pwsh.exe" }) orelse return null;
    return if (isProgram(io, p)) p else null;
}

fn commandPrompt(buf: []u8, io: std.Io, env: *const std.process.Environ.Map) ?[]const u8 {
    if (env.get("COMSPEC")) |c| if (std.fs.path.isAbsolute(c) and isProgram(io, c)) {
        if (c.len > buf.len) return null;
        @memcpy(buf[0..c.len], c);
        return buf[0..c.len];
    };
    const p = under(buf, env, "SystemRoot", &.{ "System32", "cmd.exe" }) orelse return null;
    return if (isProgram(io, p)) p else null;
}

/// System32's `cmd.exe` under `SystemRoot`, never `COMSPEC` (#686: the
/// runners' quoting is cmd's own); in `buf`, null when it isn't there.
pub fn systemCmd(buf: []u8, io: std.Io, env: *const std.process.Environ.Map) ?[]const u8 {
    const p = under(buf, env, "SystemRoot", &.{ "System32", "cmd.exe" }) orelse return null;
    return if (isProgram(io, p)) p else null;
}

/// `env`'s `key`, an absolute folder, with `parts` after it; in `buf`.
fn under(buf: []u8, env: *const std.process.Environ.Map, key: []const u8, parts: []const []const u8) ?[]const u8 {
    const root = env.get(key) orelse return null;
    if (!std.fs.path.isAbsolute(root)) return null;
    var w: std.Io.Writer = .fixed(buf);
    w.writeAll(std.mem.trimEnd(u8, root, std.fs.path.sep_str)) catch return null;
    for (parts) |p| w.print("{c}{s}", .{ std.fs.path.sep, p }) catch return null;
    return w.buffered();
}

/// Whether `path` is a file someone may run.
fn isProgram(io: std.Io, path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    if (st.kind != .file) return false;
    if (comptime !std.Io.File.Permissions.has_executable_bit) return true;
    // This user may run it (#353 review): any execute bit isn't enough.
    std.Io.Dir.cwd().access(io, path, .{ .execute = true }) catch return false;
    return true;
}

/// The profiles to offer: config.json's (those not taken out) when it
/// sets any, else `detected`.
pub fn offered(a: std.mem.Allocator, configured: []const Profile, detected: []const Profile) error{OutOfMemory}![]const Profile {
    var out: std.ArrayList(Profile) = .empty;
    for (configured) |p| if (p.path.len > 0) try out.append(a, p);
    if (out.items.len > 0) return out.items;
    return detected;
}

/// `p`'s program: its path when absolute and a program, else the name
/// found on `env`'s `PATH` (into `buf`); null when there's none.
pub fn program(buf: []u8, io: std.Io, env: *const std.process.Environ.Map, p: *const Profile) ?[]const u8 {
    const path = if (std.fs.path.isAbsolute(p.path)) p.path else env_probe.which(buf, io, env, p.path);
    if (!std.fs.path.isAbsolute(path) or !isProgram(io, path)) return null;
    return path;
}

// --- tests

const testing = std.testing;

fn tmpPath(buf: []u8, tmp: *testing.TmpDir, name: []const u8) ![]const u8 {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(testing.io, &dir_buf)];
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ dir, name });
}

fn makeProgram(tmp: *testing.TmpDir, name: []const u8) !void {
    try tmp.dir.createDirPath(testing.io, std.fs.path.dirname(name) orelse ".");
    if (comptime !std.Io.File.Permissions.has_executable_bit) return tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "x" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "#!/bin/sh\n", .flags = .{ .permissions = .fromMode(0o755) } });
}

test "program (#353 review): a file on PATH this user can't run skipped for the next; an absolute one refused" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest; // root runs anything with an x bit
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "a");
    // Executable by others only: not by its owner, this user.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a/shx", .data = "#!/bin/sh\n", .flags = .{ .permissions = .fromMode(0o601) } });
    try makeProgram(&tmp, "b/shx");
    var pa: [std.fs.max_path_bytes]u8 = undefined;
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const a = try tmpPath(&pa, &tmp, "a");
    const b = try tmpPath(&pb, &tmp, "b");
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    const path = try std.fmt.allocPrint(testing.allocator, "{s}:{s}", .{ a, b });
    defer testing.allocator.free(path);
    try env.put("PATH", path);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const got = program(&buf, testing.io, &env, &.{ .name = "x", .path = "shx" }).?;
    try testing.expect(std.mem.startsWith(u8, got, b));
    var abs: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expectEqual(null, program(&buf, testing.io, &env, &.{ .name = "x", .path = try tmpPath(&abs, &tmp, "a/shx") }));
}

test "detect (#311): the shells /etc/shells lists that are programs, one per name, nologin and false left out" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try makeProgram(&tmp, "bin/bash");
    try makeProgram(&tmp, "usr/bin/bash");
    try makeProgram(&tmp, "bin/fish");
    try makeProgram(&tmp, "sbin/nologin");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bin/notes", .data = "x", .flags = .{ .permissions = .fromMode(0o644) } });
    var b: [5][std.fs.max_path_bytes]u8 = undefined;
    const text = try std.fmt.allocPrint(testing.allocator, "# /etc/shells: valid login shells\n{s}\n{s}\n\n{s}\n{s}\n{s}\n/no/such/zsh\nrelative/sh\n", .{
        try tmpPath(&b[0], &tmp, "bin/bash"),
        try tmpPath(&b[1], &tmp, "usr/bin/bash"),
        try tmpPath(&b[2], &tmp, "sbin/nologin"),
        try tmpPath(&b[3], &tmp, "bin/notes"),
        try tmpPath(&b[4], &tmp, "bin/fish"),
    });
    defer testing.allocator.free(text);
    try tmp.dir.createDirPath(testing.io, "etc");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "etc/shells", .data = text });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try detect(arena.allocator(), testing.io, tmp.dir);
    try testing.expectEqual(2, got.len);
    try testing.expectEqualStrings("bash", got[0].name);
    try testing.expectEqualStrings(b[0][0..got[0].path.len], got[0].path);
    try testing.expectEqualStrings("fish", got[1].name);
    // No /etc/shells: none.
    var empty = testing.tmpDir(.{});
    defer empty.cleanup();
    try testing.expectEqual(0, (try detect(arena.allocator(), testing.io, empty.dir)).len);
    // Offered: config.json's when it sets any (those taken out skipped).
    const configured = [_]Profile{ .{ .name = "gone", .path = "" }, .{ .name = "nix", .path = "/run/nix-shell" } };
    try testing.expectEqualStrings("nix", (try offered(arena.allocator(), &configured, got))[0].name);
    try testing.expectEqual(2, (try offered(arena.allocator(), configured[0..1], got)).len);
}

test "program (#311): an absolute path when it's a program; a name found on PATH; else none" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try makeProgram(&tmp, "bin/fish");
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const fish = try tmpPath(&pb, &tmp, "bin/fish");
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("PATH", try tmpPath(&db, &tmp, "bin"));
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings(fish, program(&buf, testing.io, &env, &.{ .name = "a", .path = fish }).?);
    try testing.expectEqualStrings(fish, program(&buf, testing.io, &env, &.{ .name = "b", .path = "fish" }).?);
    try testing.expectEqual(null, program(&buf, testing.io, &env, &.{ .name = "c", .path = "zsh" }));
    try testing.expectEqual(null, program(&buf, testing.io, &env, &.{ .name = "d", .path = "/no/such/zsh" }));
}

test "#671: the shells on Windows where they are, PowerShell first; Git Bash a login shell; a relative COMSPEC passed over" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const root = rb[0..try tmp.dir.realPath(testing.io, &rb)];
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const j = struct {
        fn of(al: std.mem.Allocator, parts: []const []const u8) ![]const u8 {
            return std.fs.path.join(al, parts);
        }
    }.of;
    try makeProgram(&tmp, "Windows/System32/cmd.exe");
    try makeProgram(&tmp, "Windows/System32/WindowsPowerShell/v1.0/powershell.exe");
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("SystemRoot", try j(a, &.{ root, "Windows" }));
    try env.put("ProgramFiles", try j(a, &.{ root, "Program Files" }));
    try env.put("COMSPEC", "cmd.exe");
    try env.put("PATH", try j(a, &.{ root, "nothing" }));
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    // No pwsh: Windows PowerShell is the shell.
    try testing.expectEqualStrings(try j(a, &.{ root, "Windows", "System32", "WindowsPowerShell", "v1.0", "powershell.exe" }), windowsShell(&buf, testing.io, &env).?);
    var got = try detectWindows(a, testing.io, &env);
    try testing.expectEqual(2, got.len);
    try testing.expectEqualStrings("Windows PowerShell", got[0].name);
    try testing.expectEqualStrings("Command Prompt", got[1].name);
    try testing.expectEqualStrings(try j(a, &.{ root, "Windows", "System32", "cmd.exe" }), got[1].path);

    // PowerShell 7 in its own folder, Git Bash, an absolute COMSPEC.
    try makeProgram(&tmp, "Program Files/PowerShell/7/pwsh.exe");
    try makeProgram(&tmp, "Program Files/Git/bin/bash.exe");
    try makeProgram(&tmp, "tools/cmd.exe");
    try env.put("COMSPEC", try j(a, &.{ root, "tools", "cmd.exe" }));
    got = try detectWindows(a, testing.io, &env);
    try testing.expectEqual(4, got.len);
    try testing.expectEqualStrings("PowerShell", got[0].name);
    try testing.expectEqualStrings(try j(a, &.{ root, "Program Files", "PowerShell", "7", "pwsh.exe" }), got[0].path);
    try testing.expectEqualStrings(try j(a, &.{ root, "tools", "cmd.exe" }), got[2].path);
    try testing.expectEqualStrings("Git Bash", got[3].name);
    try testing.expectEqualStrings("--login", got[3].args[0]);
    try testing.expectEqualStrings(got[0].path, windowsShell(&buf, testing.io, &env).?);

    // pwsh on PATH first.
    try makeProgram(&tmp, "bin/pwsh.exe");
    try env.put("PATH", try j(a, &.{ root, "bin" }));
    try testing.expectEqualStrings(try j(a, &.{ root, "bin", "pwsh.exe" }), windowsShell(&buf, testing.io, &env).?);

    // Nothing there: no shell.
    var bare: std.process.Environ.Map = .init(testing.allocator);
    defer bare.deinit();
    try testing.expectEqual(null, windowsShell(&buf, testing.io, &bare));
    try testing.expectEqual(0, (try detectWindows(a, testing.io, &bare)).len);
}
