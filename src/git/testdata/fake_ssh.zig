// SPDX-License-Identifier: MIT

//! A fake `ssh` for the git transport's tests (#464), on every system
//! (a shell script doesn't run on Windows): called as git calls ssh
//! (`[options] [user@]host "git-upload-pack '<path>'"`), it writes its
//! arguments and `GIT_PROTOCOL` to `FAKE_SSH_LOG` when set, then runs the
//! remote command's service on this machine (`git upload-pack <path>`,
//! the path's quotes read as `sh` reads git's `sq_quote`), its stdio
//! ssh's. `FAKE_SSH_MODE` makes it fail as ssh does instead: `refused` (a
//! key refused), `hostkey` (an unknown host key), `stuck` (never answers,
//! gone after 30 s).

const std = @import("std");

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const env = init.environ_map;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var stderr = std.Io.File.stderr().writerStreaming(io, &.{});
    const mode = env.get("FAKE_SSH_MODE") orelse "";
    if (std.mem.eql(u8, mode, "refused")) {
        try stderr.interface.writeAll("git@example.org: Permission denied (publickey).\n");
        return 255;
    }
    if (std.mem.eql(u8, mode, "hostkey")) {
        try stderr.interface.writeAll("No ED25519 host key is known for example.org and you have requested strict checking.\nHost key verification failed.\n");
        return 255;
    }
    if (std.mem.eql(u8, mode, "stuck")) {
        try io.sleep(.fromSeconds(30), .awake);
        return 0;
    }
    if (env.get("FAKE_SSH_LOG")) |path| {
        var log: std.ArrayList(u8) = .empty;
        defer log.deinit(gpa);
        try log.print(gpa, "GIT_PROTOCOL={s}\n", .{env.get("GIT_PROTOCOL") orelse ""});
        for (args[1..]) |a| try log.print(gpa, "{s}\n", .{a});
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = log.items });
    }
    if (args.len < 2) return 2;
    // `git-<service> '<path>'`.
    const remote = args[args.len - 1];
    const space = std.mem.indexOfScalar(u8, remote, ' ') orelse return 2;
    const service = remote[0..space];
    if (!std.mem.startsWith(u8, service, "git-")) return 2;
    var path: std.ArrayList(u8) = .empty;
    defer path.deinit(gpa);
    var quoted = false;
    var i = space + 1;
    while (i < remote.len) : (i += 1) switch (remote[i]) {
        '\'' => quoted = !quoted,
        '\\' => if (!quoted and i + 1 < remote.len) {
            i += 1;
            try path.append(gpa, remote[i]);
        } else try path.append(gpa, '\\'),
        else => |c| try path.append(gpa, c),
    };
    // `ssh://host/C:/x` on Windows: the drive's path.
    var p: []const u8 = path.items;
    if (p.len > 3 and p[0] == '/' and p[2] == ':' and std.ascii.isAlphabetic(p[1])) p = p[1..];
    var child = try std.process.spawn(io, .{ .argv = &.{ "git", service["git-".len..], p }, .environ_map = env });
    const term = try child.wait(io);
    return switch (term) {
        .exited => |code| code,
        else => 128,
    };
}
