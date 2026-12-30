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
    /// #604: a JVM for Java and Kotlin's servers; its program is put in
    /// a command's `${runtime}`, not before it (JVM options come first).
    java,

    pub fn parse(name: []const u8) ?Kind {
        return std.meta.stringToEnum(Kind, name);
    }

    /// As said to the user: its name, the oldest taken, swala's own.
    pub fn title(k: Kind) []const u8 {
        return switch (k) {
            .node => "Node.js",
            .java => "Java",
        };
    }
    pub fn minText(k: Kind) []const u8 {
        return switch (k) {
            .node => min_text,
            .java => std.fmt.comptimePrint("{d}", .{java_min}),
        };
    }
    pub fn ownVersion(k: Kind) []const u8 {
        return switch (k) {
            .node => node_version,
            .java => java_version,
        };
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

/// The oldest system Java taken (#604): Eclipse JDT LS's, a feature
/// release (the first number `java --version` prints).
pub const java_min = 21;

/// The Temurin JRE swala downloads (21, an LTS release; adoptium's
/// temurin21-binaries, its SHA-256s from each asset's `.sha256.txt`).
pub const java_version = "21.0.13.1+2";

/// This system's pinned JRE, by its libc (`download.libc`: Alpine's
/// build on musl), or null where swala downloads none.
pub fn java() ?download.Download {
    const sys = download.system orelse return null;
    const musl = download.libc == .musl;
    if (std.mem.eql(u8, sys, "linux-x86_64")) return if (musl)
        jre("x64_alpine-linux", "72835f41a468ae949fc058f8ec6a73d303ca3e5ea165621e08aacb36bb537bba", 52334950)
    else
        jre("x64_linux", "18f44fab9065217f3ba61d0eef8a7b5f3c3713aa7293001b0d4ac10ede3850f0", 52190567);
    if (std.mem.eql(u8, sys, "linux-aarch64")) return if (musl)
        jre("aarch64_alpine-linux", "0236751150c82f1ef91be8cc32a36091a95e97650285fea848f2bb82311e5da7", 51326014)
    else
        jre("aarch64_linux", "52bc58323d9266538a6361a3cf8365fc1186dd9510d7f33f623681c4aabb7e72", 51283573);
    return null;
}

fn jre(comptime system: []const u8, comptime hex: *const [64]u8, size: u64) download.Download {
    var sha: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&sha, hex) catch unreachable;
    return .{
        .url = "https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.13.1%2B2/OpenJDK21U-jre_" ++ system ++ "_hotspot_21.0.13.1_2.tar.gz",
        .sha256 = sha,
        .size = size,
        .format = .tar_gz,
        // Within its one top folder (`jdk-<version>-jre/`), as unpacked.
        .program = "bin/java",
        .whole = true,
        .skip_links = true,
    };
}

/// Where swala's own Java goes: `<runtimes>/java-<version>`; its program
/// `java` there, a link into `java.pkg/`.
pub fn javaDir(buf: []u8, runtimes: []const u8) error{NoSpaceLeft}![]const u8 {
    return std.fmt.bufPrint(buf, "{s}/java-{s}", .{ runtimes, java_version });
}

/// The feature release `java --version` prints first ("openjdk 21.0.5
/// 2024-10-15 LTS", "java 25 2025-09-16 LTS", "openjdk 21-ea"), or null
/// when it can't be run (Java 8 has no `--version`) or prints something
/// else. `--version` writes to stdout, all `format.probe` reads.
pub fn javaVersion(gpa: std.mem.Allocator, io: std.Io, path: []const u8) ?u32 {
    const out = @import("../format.zig").probe(gpa, io, &.{ path, "--version" }, probe_ms) orelse return null;
    defer gpa.free(out);
    return javaFeature(out);
}

fn javaFeature(out: []const u8) ?u32 {
    const first = out[0 .. std.mem.indexOfScalar(u8, out, '\n') orelse out.len];
    var words = std.mem.tokenizeAny(u8, first, " \t\r");
    _ = words.next() orelse return null;
    const v = words.next() orelse return null;
    var n: usize = 0;
    while (n < v.len and std.ascii.isDigit(v[n])) n += 1;
    if (n == 0 or (n < v.len and v[n] != '.' and v[n] != '-' and v[n] != '+')) return null;
    return std.fmt.parseInt(u32, v[0..n], 10) catch null;
}

const testing = std.testing;

test "runtime (#604): Java's feature release from `java --version`'s first line; what doesn't read null" {
    try testing.expectEqual(21, javaFeature("openjdk 21.0.5 2024-10-15 LTS\nOpenJDK Runtime Environment Temurin-21.0.5+11 (build 21.0.5+11-LTS)\n").?);
    try testing.expectEqual(25, javaFeature("java 25 2025-09-16 LTS\n").?);
    try testing.expectEqual(21, javaFeature("openjdk 21-ea 2023-09-19\n").?);
    try testing.expectEqual(17, javaFeature("openjdk 17.0.12 2024-07-16\n").?);
    try testing.expectEqual(null, javaFeature("garbage"));
    try testing.expectEqual(null, javaFeature(""));
    try testing.expectEqual(null, javaFeature("openjdk version \"1.8.0_412\""));
    try testing.expectEqual(null, javaFeature("openjdk 99999999999 x"));
    if (@import("builtin").os.tag != .linux) return;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "java17", .data = "#!/bin/sh\necho 'openjdk 17.0.12 2024-07-16'\n", .flags = .{ .permissions = .executable_file } });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "java8", .data = "#!/bin/sh\necho 'Unrecognized option: --version' >&2\nexit 1\n", .flags = .{ .permissions = .executable_file } });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    var p: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expectEqual(17, javaVersion(testing.allocator, testing.io, try std.fmt.bufPrint(&p, "{s}/java17", .{root})).?);
    try testing.expectEqual(null, javaVersion(testing.allocator, testing.io, try std.fmt.bufPrint(&p, "{s}/java8", .{root})));
}

test "runtime (#604): the pinned Temurin JRE: unpacked whole, its links passed over, Alpine's on musl" {
    if (download.system == null) return error.SkipZigTest;
    const saved = download.libc;
    defer download.libc = saved;
    download.libc = .glibc;
    const g = java().?;
    try testing.expect(std.mem.startsWith(u8, g.url, "https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.13.1%2B2/OpenJDK21U-jre_"));
    try testing.expect(std.mem.indexOf(u8, g.url, "_linux_hotspot_") != null);
    try testing.expect(g.whole and g.skip_links);
    try testing.expectEqual(.tar_gz, g.format);
    try testing.expectEqualStrings("bin/java", g.program);
    download.libc = .musl;
    const m = java().?;
    try testing.expect(std.mem.indexOf(u8, m.url, "_alpine-linux_hotspot_") != null);
    try testing.expect(!std.mem.eql(u8, &g.sha256, &m.sha256));
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("/d/runtimes/java-21.0.13.1+2", try javaDir(&buf, "/d/runtimes"));
}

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
