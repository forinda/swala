// SPDX-License-Identifier: MIT

//! Server downloads asked of a catalog (#263) rather than pinned in a
//! plugin's manifest (#99): a plugin's server says `"catalog": "zigtools"`
//! and, when its program isn't found, the window asks the catalog which
//! build fits and downloads that.
//!
//! - `zigtools`: ZLS, the build that matches the Zig on the merged `PATH`
//!   (`zig version`), from zigtools' select-version API
//!   (https://github.com/zigtools/release-worker): per target a `tarball`
//!   (`tar.xz`), its `shasum` (SHA-256) and `size`; "no build" answered
//!   with a `message`. The tarball is checked against that SHA-256 and,
//!   beside it, its `.minisig` under zigtools' key pinned here
//!   (`lsp/minisign.zig`), so a catalog answering with another file
//!   (another release, another host's) is refused.
// ponytail: ZLS only; Zig itself (ziglang.org's index.json and its
// mirrors), a `zig.version` setting and catalog answers cached a day
// wait for #263's follow-up. `zig version` runs on the frame thread when
// Download is pressed (about 10 ms).

const std = @import("std");
const Download = @import("download.zig").Download;
const minisign = @import("minisign.zig");

pub const Kind = enum {
    zigtools,

    /// The key its builds are signed with.
    pub fn key(k: Kind) minisign.PublicKey {
        if (@import("builtin").is_test) if (test_key) |t| return t;
        return switch (k) {
            // https://github.com/zigtools/release-worker
            .zigtools => minisign.PublicKey.parse("RWR+9B91GBZ0zOjh6Lr17+zKf5BoSuFvrx2xSeDE57uIYvnKBGmMjOex") catch unreachable,
        };
    }

    /// Its name in a manifest.
    pub fn parse(name: []const u8) ?Kind {
        return std.meta.stringToEnum(Kind, name);
    }
};

/// Tests' own key in place of every catalog's.
pub var test_key: ?minisign.PublicKey = null;

/// A download's most, as the catalog may say.
pub const max_size = @import("download.zig").max_size;

/// The question for a Zig `version` (as `zig version` prints it).
pub fn url(buf: []u8, kind: Kind, version: []const u8) error{ NoSpaceLeft, BadVersion }![]const u8 {
    switch (kind) {
        .zigtools => {
            if (!validVersion(version)) return error.BadVersion;
            var w: std.Io.Writer = .fixed(buf);
            w.writeAll("https://releases.zigtools.org/v1/zls/select-version?zig_version=") catch return error.NoSpaceLeft;
            for (version) |c| (if (c == '+') w.writeAll("%2B") else w.writeByte(c)) catch return error.NoSpaceLeft;
            w.writeAll("&compatibility=only-runtime") catch return error.NoSpaceLeft;
            return w.buffered();
        },
    }
}

/// A version as Zig prints one: digits, letters, `.`, `-`, `+`.
fn validVersion(v: []const u8) bool {
    if (v.len == 0 or v.len > 64 or !std.ascii.isDigit(v[0])) return false;
    for (v) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == '+')) return false;
    return true;
}

/// What a catalog answered.
pub const Answer = union(enum) {
    /// The build for this system: `download.url` is the tarball,
    /// `signature` its `.minisig`, `file` the name its signature must name.
    found: struct { version: []const u8, download: Download, signature: []const u8, file: []const u8 },
    /// No build: why, in the catalog's words (cut to a line).
    none: []const u8,
};

pub const Error = error{ OutOfMemory, Malformed };

/// The catalog's answer `body` for `system` (`download.system`'s name);
/// strings in `a`.
pub fn answer(a: std.mem.Allocator, kind: Kind, body: []const u8, system: []const u8) Error!Answer {
    switch (kind) {
        .zigtools => {
            const v = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{ .max_value_len = 4096 }) catch return error.Malformed;
            if (v != .object) return error.Malformed;
            const o = v.object;
            for ([_][]const u8{ "message", "error" }) |k| if (o.get(k)) |m| if (m == .string) return .{ .none = try oneLine(a, m.string) };
            const version = str(o, "version") orelse return error.Malformed;
            if (!validVersion(version)) return error.Malformed;
            // zigtools names targets `<arch>-<os>`; swala's are `<os>-<arch>`.
            const dash = std.mem.indexOfScalar(u8, system, '-') orelse return error.Malformed;
            const target = try std.fmt.allocPrint(a, "{s}-{s}", .{ system[dash + 1 ..], system[0..dash] });
            const t = o.get(target) orelse return .{ .none = try std.fmt.allocPrint(a, "ZLS {s} has no build for {s}", .{ version, target }) };
            if (t != .object) return error.Malformed;
            const tarball = str(t.object, "tarball") orelse return error.Malformed;
            if (!std.mem.startsWith(u8, tarball, "https://") or tarball.len > 1024 or !std.mem.endsWith(u8, tarball, ".tar.xz")) return error.Malformed;
            for (tarball) |c| if (c <= ' ' or c >= 0x7f) return error.Malformed;
            var sha: [32]u8 = undefined;
            const hex = str(t.object, "shasum") orelse return error.Malformed;
            if (hex.len != 64) return error.Malformed;
            _ = std.fmt.hexToBytes(&sha, hex) catch return error.Malformed;
            const size: u64 = switch (t.object.get("size") orelse return error.Malformed) {
                .string => |s| std.fmt.parseInt(u64, s, 10) catch return error.Malformed,
                .integer => |i| std.math.cast(u64, i) orelse return error.Malformed,
                else => return error.Malformed,
            };
            if (size == 0 or size > max_size) return error.Malformed;
            return .{ .found = .{
                .version = version,
                .download = .{ .url = tarball, .sha256 = sha, .size = size, .format = .tar_xz, .program = "zls", .catalog = kind },
                .signature = try std.fmt.allocPrint(a, "{s}.minisig", .{tarball}),
                .file = tarball[std.mem.lastIndexOfScalar(u8, tarball, '/').? + 1 ..],
            } };
        },
    }
}

fn str(o: std.json.ObjectMap, k: []const u8) ?[]const u8 {
    const v = o.get(k) orelse return null;
    return if (v == .string) v.string else null;
}

fn oneLine(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    const cut = s[0..@min(s.len, 160)];
    const out = try a.dupe(u8, cut);
    for (out) |*c| if (c.* < ' ' or c.* == 0x7f) {
        c.* = ' ';
    };
    return out;
}

/// The Zig at `zig` (a path), as `zig version` prints it; null when it
/// can't be run or prints no version. Owned.
pub fn zigVersion(gpa: std.mem.Allocator, io: std.Io, zig: []const u8) ?[]u8 {
    const res = std.process.run(gpa, io, .{ .argv = &.{ zig, "version" }, .stdout_limit = .limited(256), .stderr_limit = .limited(4096) }) catch return null;
    defer gpa.free(res.stderr);
    const v = std.mem.trim(u8, res.stdout, " \t\r\n");
    if (res.term != .exited or res.term.exited != 0 or !validVersion(v)) {
        gpa.free(res.stdout);
        return null;
    }
    const out = gpa.dupe(u8, v) catch null;
    gpa.free(res.stdout);
    return out;
}

// --- tests

const testing = std.testing;

test "catalog (#263): the question for a Zig version, its `+` escaped; nothing but a version taken" {
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("https://releases.zigtools.org/v1/zls/select-version?zig_version=0.15.1&compatibility=only-runtime", try url(&buf, .zigtools, "0.15.1"));
    try testing.expectEqualStrings("https://releases.zigtools.org/v1/zls/select-version?zig_version=0.16.0-dev.1%2Babc&compatibility=only-runtime", try url(&buf, .zigtools, "0.16.0-dev.1+abc"));
    try testing.expectError(error.BadVersion, url(&buf, .zigtools, "0.15.1&x=y"));
    try testing.expectError(error.BadVersion, url(&buf, .zigtools, ""));
}

test "catalog (#263): zigtools' answer read for this system; no build, a catalog's refusal and malformed answers said" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body =
        \\{"version":"0.15.1","date":"2025-12-05","aarch64-linux":{"tarball":"https://builds.zigtools.org/zls-aarch64-linux-0.15.1.tar.xz","shasum":"a2daa860a0e0cd1410491ff9703c6aaca96defd833b88af6a9811d6ff04fc13b","size":"3563348"},
        \\"x86_64-linux":{"tarball":"https://builds.zigtools.org/zls-x86_64-linux-0.15.1.tar.xz","shasum":"3bb38f522cb23213e8c075ac6b170273fe49b4274b8c12b034cc496407400067","size":"3587120"}}
    ;
    const got = (try answer(a, .zigtools, body, "linux-x86_64")).found;
    try testing.expectEqualStrings("0.15.1", got.version);
    try testing.expectEqualStrings("https://builds.zigtools.org/zls-x86_64-linux-0.15.1.tar.xz", got.download.url);
    try testing.expectEqualStrings("https://builds.zigtools.org/zls-x86_64-linux-0.15.1.tar.xz.minisig", got.signature);
    try testing.expectEqualStrings("zls-x86_64-linux-0.15.1.tar.xz", got.file);
    try testing.expectEqual(3587120, got.download.size);
    try testing.expectEqual(.tar_xz, got.download.format);
    try testing.expectEqual(0x3b, got.download.sha256[0]);
    try testing.expectEqualStrings("ZLS 0.15.1 has no build for riscv64-linux", (try answer(a, .zigtools, body, "linux-riscv64")).none);
    try testing.expectEqualStrings("ZLS has no builds for Zig 0.99", (try answer(a, .zigtools, "{\"code\":1,\"message\":\"ZLS has no builds for Zig 0.99\"}", "linux-x86_64")).none);
    try testing.expectEqualStrings("bad  version", (try answer(a, .zigtools, "{\"error\":\"bad\\n version\"}", "linux-x86_64")).none);
    for ([_][]const u8{
        "",                                                                                                                                                                               "[]",                                                                                                                "{}",                                                                                                                                                                                        "{\"version\":\"0.15.1\",\"x86_64-linux\":{}}",
        "{\"version\":\"0.15.1\",\"x86_64-linux\":{\"tarball\":\"http://x/zls.tar.xz\",\"shasum\":\"3bb38f522cb23213e8c075ac6b170273fe49b4274b8c12b034cc496407400067\",\"size\":\"1\"}}", "{\"version\":\"0.15.1\",\"x86_64-linux\":{\"tarball\":\"https://x/zls.tar.xz\",\"shasum\":\"00\",\"size\":\"1\"}}", "{\"version\":\"0.15.1\",\"x86_64-linux\":{\"tarball\":\"https://x/zls.tar.xz\",\"shasum\":\"3bb38f522cb23213e8c075ac6b170273fe49b4274b8c12b034cc496407400067\",\"size\":\"99999999999\"}}",
    }) |bad| try testing.expectError(error.Malformed, answer(a, .zigtools, bad, "linux-x86_64"));
    for (0..body.len) |n| _ = answer(a, .zigtools, body[0..n], "linux-x86_64") catch {};
}

test "catalog (#263): the Zig on PATH asked its version; a program that isn't Zig gives none" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "zig", .data = "#!/bin/sh\necho 0.15.1\n", .flags = .{ .permissions = .executable_file } });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "nope", .data = "#!/bin/sh\necho 'not a version; rm -rf'\n", .flags = .{ .permissions = .executable_file } });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPathFile(testing.io, ".", &buf)];
    var p1: [std.fs.max_path_bytes]u8 = undefined;
    const v = zigVersion(testing.allocator, testing.io, try std.fmt.bufPrint(&p1, "{s}/zig", .{root})).?;
    defer testing.allocator.free(v);
    try testing.expectEqualStrings("0.15.1", v);
    try testing.expectEqual(null, zigVersion(testing.allocator, testing.io, try std.fmt.bufPrint(&p1, "{s}/nope", .{root})));
    try testing.expectEqual(null, zigVersion(testing.allocator, testing.io, try std.fmt.bufPrint(&p1, "{s}/missing", .{root})));
}
