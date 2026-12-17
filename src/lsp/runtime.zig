// SPDX-License-Identifier: MIT

//! A runtime a plugin's server runs on (#259): `"runtime": "node"` in its
//! manifest. The server's own program (a plugin's copy, as #99 downloads
//! typescript-language-server's `cli.mjs`) is then run by Node: the
//! system's `node` on the merged `PATH` when it's `min_version` or later,
//! else swala's own, a Node.js build pinned here (`node`), downloaded when
//! wanted into `<data>/swala/runtimes/node-v<version>/bin/node` and
//! shared by every plugin. Its SHA-256 is pinned here, from the release's
//! `SHASUMS256.txt` (https://nodejs.org/dist/v26.15.0/SHASUMS256.txt),
//! never fetched beside it. Only the `node` program is taken out of the
//! build: no npm, no packages installed.
// ponytail: Node alone, no npm: servers that need their own packages
// installed (emmet-language-server, pyright) still want Node and npm on
// PATH; `npm install --ignore-scripts` with the pinned Node is the
// upgrade. `node --version` runs on the frame thread, once per folder,
// for at most `probe_ms`.

const std = @import("std");
const download = @import("download.zig");

pub const Kind = enum {
    node,

    pub fn parse(name: []const u8) ?Kind {
        return std.meta.stringToEnum(Kind, name);
    }
};

/// The oldest system Node taken: typescript-language-server 6.1.0's
/// `engines` (`>=22.22.2`), compared whole, not by its major alone.
pub const min_version: std.SemanticVersion = .{ .major = 22, .minor = 22, .patch = 2 };
/// `min_version` as said to the user.
pub const min_text = "22.22.2";

/// The Node.js build swala downloads (an LTS release).
pub const node_version = "26.15.0";

/// This system's pinned build, or null where swala downloads none.
pub const node: ?download.Download = if (download.system) |sys|
    if (std.mem.eql(u8, sys, "linux-x86_64")) build("x64", "8cca2e7a67e8e7d21ba7929638b18c5ad1c77a3229c1105b687dd1522b7c3fc6", 34798980) else if (std.mem.eql(u8, sys, "linux-aarch64")) build("arm64", "9e5b85bcf94d014fa1790a3215f9d72974ad5832fa9f9b9459fa01d415fd30af", 33372680) else null
else
    null;

fn build(comptime arch: []const u8, comptime hex: *const [64]u8, size: u64) download.Download {
    const name = "node-v" ++ node_version ++ "-linux-" ++ arch;
    var sha: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&sha, hex) catch unreachable;
    return .{ .url = "https://nodejs.org/dist/v" ++ node_version ++ "/" ++ name ++ ".tar.xz", .sha256 = sha, .size = size, .format = .tar_xz, .program = name ++ "/bin/node" };
}

/// Whether swala's Node build for `sys` can run on the system under
/// `root` ("" the real one): the builds are glibc's, their loader must be
/// there (a musl system has none; swala's own being static says nothing).
pub fn nodeRunsUnder(io: std.Io, root: []const u8, sys: []const u8) bool {
    const loader = if (std.mem.eql(u8, sys, "linux-x86_64"))
        "/lib64/ld-linux-x86-64.so.2"
    else if (std.mem.eql(u8, sys, "linux-aarch64"))
        "/lib/ld-linux-aarch64.so.1"
    else
        return false;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}{s}", .{ root, loader }) catch return false;
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// `nodeRunsUnder` this system.
pub fn nodeRunsHere(io: std.Io) bool {
    return nodeRunsUnder(io, "", download.system orelse return false);
}

/// Where swala's own Node goes: `<runtimes>/node-v<version>/bin`.
pub fn nodeBin(buf: []u8, runtimes: []const u8) error{NoSpaceLeft}![]const u8 {
    return std.fmt.bufPrint(buf, "{s}/node-v{s}/bin", .{ runtimes, node_version });
}

/// Room for what `node --version` prints, which a version's pre-release
/// and build parts point into.
pub const VersionText = [64]u8;

/// The version `node --version` prints ("v22.1.0"), or null when it
/// can't be run or prints something else (or more than `VersionText`
/// holds). Its `pre` and `build` point into `text`: good while it is.
pub fn nodeVersion(gpa: std.mem.Allocator, io: std.Io, path: []const u8, text: *VersionText) ?std.SemanticVersion {
    const out = @import("../format.zig").probe(gpa, io, &.{ path, "--version" }, probe_ms) orelse return null;
    defer gpa.free(out);
    const v = std.mem.trim(u8, out, " \t\r\n");
    if (v.len > text.len) return null;
    @memcpy(text[0..v.len], v);
    return version(text[0..v.len]);
}

/// Whether `v` is `min_version` or later.
pub fn newEnough(v: ?std.SemanticVersion) bool {
    return if (v) |x| x.order(min_version) != .lt else false;
}

/// `node --version`, at most (its exit too): it runs on the frame thread.
pub const probe_ms = 2000;

fn version(v: []const u8) ?std.SemanticVersion {
    if (v.len < 2 or v[0] != 'v') return null;
    return std.SemanticVersion.parse(v[1..]) catch null;
}

const testing = std.testing;

test "runtime (#259, #298 review): Node's version read from `node --version`, compared whole against 22.22.2" {
    try testing.expectEqual(22, version("v22.11.0").?.major);
    try testing.expectEqual(null, version("22.11.0"));
    try testing.expectEqual(null, version("vx.1"));
    try testing.expectEqual(null, version("v"));
    try testing.expect(!newEnough(version("v20.18.0")));
    try testing.expect(!newEnough(version("v22.22.1")));
    try testing.expect(!newEnough(version("v22.9.0")));
    try testing.expect(newEnough(version("v22.22.2")));
    try testing.expect(newEnough(version("v23.0.0")));
    try testing.expect(!newEnough(null));
    if (@import("builtin").os.tag != .linux) return;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "node", .data = "#!/bin/sh\necho v18.20.4\n", .flags = .{ .permissions = .executable_file } });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    var p: [std.fs.max_path_bytes]u8 = undefined;
    var text: VersionText = undefined;
    try testing.expectEqual(18, nodeVersion(testing.allocator, testing.io, try std.fmt.bufPrint(&p, "{s}/node", .{root}), &text).?.major);
    try testing.expectEqual(null, nodeVersion(testing.allocator, testing.io, try std.fmt.bufPrint(&p, "{s}/none", .{root}), &text));
}

test "runtime (#259): this system's pinned Node build: nodejs.org's https URL, the program inside it" {
    const n = node orelse return error.SkipZigTest;
    try testing.expect(std.mem.startsWith(u8, n.url, "https://nodejs.org/dist/v26.15.0/node-v26.15.0-linux-"));
    try testing.expect(std.mem.endsWith(u8, n.program, "/bin/node"));
    try testing.expectEqual(.tar_xz, n.format);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("/d/runtimes/node-v26.15.0/bin", try nodeBin(&buf, "/d/runtimes"));
}

test "runtime (#298 review): swala's Node is offered only where its glibc loader is (none on a musl system)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    try testing.expect(!nodeRunsUnder(testing.io, root, "linux-x86_64"));
    try tmp.dir.createDirPath(testing.io, "lib64");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "lib64/ld-linux-x86-64.so.2", .data = "" });
    try testing.expect(nodeRunsUnder(testing.io, root, "linux-x86_64"));
    try testing.expect(!nodeRunsUnder(testing.io, root, "linux-aarch64"));
    try tmp.dir.createDirPath(testing.io, "lib");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "lib/ld-linux-aarch64.so.1", .data = "" });
    try testing.expect(nodeRunsUnder(testing.io, root, "linux-aarch64"));
    try testing.expect(!nodeRunsUnder(testing.io, root, "macos-aarch64"));
}

test "runtime (#298 review): a `node` that hangs on --version is given up on, not waited for" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "node", .data = "#!/bin/sh\nexec 1>&- 2>&-\nsleep 30\n", .flags = .{ .permissions = .executable_file } });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = buf[0..try tmp.dir.realPathFile(testing.io, "node", &buf)];
    const t = std.Io.Timestamp.now(testing.io, .awake);
    var text: VersionText = undefined;
    try testing.expectEqual(null, nodeVersion(testing.allocator, testing.io, path, &text));
    try testing.expect(t.untilNow(testing.io, .awake).toMilliseconds() < 5000);
}

test "runtime (#332 review): a pre-release Node's suffix stays readable after nodeVersion returns" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "node", .data = "#!/bin/sh\necho v22.1.0-rc.1\n", .flags = .{ .permissions = .executable_file } });
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = pbuf[0..try tmp.dir.realPathFile(testing.io, ".", &pbuf)];
    var nbuf: [std.fs.max_path_bytes]u8 = undefined;
    const prog = try std.fmt.bufPrint(&nbuf, "{s}/node", .{dir});
    var text: VersionText = undefined;
    const v = nodeVersion(testing.allocator, testing.io, prog, &text).?;
    try testing.expectEqualStrings("rc.1", v.pre.?);
    try testing.expect(!newEnough(v));
}
