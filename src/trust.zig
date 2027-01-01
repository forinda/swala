// SPDX-License-Identifier: MIT

//! Workspace trust (#152): the folders whose own settings may run
//! programs. A project's `.swala/config.json` naming a program (a
//! language server, a plugin turned on) runs that project's code, so
//! those keys (`config.gated_keys`) apply only once the folder is
//! trusted, as VS Code's workspace trust and Zed's restricted mode do.
//! A folder trusted trusts the folders inside it.
//!
//! Kept in swala's state folder (`$XDG_STATE_HOME/swala`, else
//! `~/.local/state/swala`) as `trusted.txt`, one absolute path per
//! line; written whole on each change (a temporary file, then a
//! rename). Lines that aren't absolute paths are left out.
// ponytail: a folder chosen not to be trusted isn't kept: it's asked
// again the next time it opens. Keep a list of those if asking again
// gets in the way.

const std = @import("std");
const log = std.log.scoped(.swala);

/// The file's name in the state folder.
pub const file_name = "trusted.txt";
/// Most folders kept; past it, the oldest go.
pub const max = 256;
const max_file = max * (std.fs.max_path_bytes + 1);

pub const Trust = struct {
    /// The trusted folders, oldest first.
    folders: std.ArrayList([]u8) = .empty,
    /// Counts the changes `set` made: work refused for trust is tried
    /// again when it moves.
    changes: u64 = 0,

    pub fn deinit(t: *Trust, gpa: std.mem.Allocator) void {
        for (t.folders.items) |p| gpa.free(p);
        t.folders.deinit(gpa);
        t.* = undefined;
    }

    /// Whether `folder` (absolute) is trusted: it or a folder it's in.
    pub fn trusts(t: *const Trust, folder: []const u8) bool {
        // A path with `.` or `..` parts isn't where its text says: not
        // trusted by its text (callers pass real paths).
        if (std.fs.path.isAbsolute(folder) and !normal(folder)) return false;
        const f = trimmed(folder);
        for (t.folders.items) |p| {
            if (std.mem.eql(u8, p, "/")) return true;
            // A drive's root (`C:\\`) ends in its separator: all under it.
            if (std.mem.indexOfScalar(u8, seps, p[p.len - 1]) != null) {
                if (std.mem.startsWith(u8, folder, p) or std.mem.eql(u8, f, p)) return true;
                continue;
            }
            if (std.mem.startsWith(u8, f, p) and (f.len == p.len or std.mem.indexOfScalar(u8, seps, f[p.len]) != null)) return true;
        }
        return false;
    }

    /// Trusts `folder` (absolute, one line) or takes it out: only its own
    /// line, not a folder it's in.
    pub fn set(t: *Trust, gpa: std.mem.Allocator, folder: []const u8, trusted: bool) error{OutOfMemory}!void {
        const f = trimmed(folder);
        if (!usable(f)) return;
        for (t.folders.items, 0..) |p, i| if (std.mem.eql(u8, p, f)) {
            if (trusted) return;
            gpa.free(t.folders.orderedRemove(i));
            t.changes +%= 1;
            return;
        };
        if (!trusted) return;
        if (t.folders.items.len == max) gpa.free(t.folders.orderedRemove(0));
        const own = try gpa.dupe(u8, f);
        errdefer gpa.free(own);
        try t.folders.append(gpa, own);
        t.changes +%= 1;
    }

    /// The list `text` holds; lines that aren't absolute paths left out.
    pub fn parse(gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}!Trust {
        var t: Trust = .{};
        errdefer t.deinit(gpa);
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| try t.set(gpa, line, true);
        return t;
    }

    /// The list kept in `dir`; empty when there's none or it can't be
    /// read.
    pub fn load(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) error{OutOfMemory}!Trust {
        const text = dir.readFileAlloc(io, file_name, gpa, .limited(max_file)) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => return .{},
            else => {
                log.warn("{s}: {t}; no folder trusted", .{ file_name, e });
                return .{};
            },
        };
        defer gpa.free(text);
        return parse(gpa, text);
    }

    /// Writes the list to `dir` (a temporary file renamed over the old).
    pub fn save(t: *const Trust, gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) void {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        for (t.folders.items) |p| out.writer.print("{s}\n", .{p}) catch {
            log.warn("{s}: out of memory; trust not kept", .{file_name});
            return;
        };
        const tmp = file_name ++ ".new";
        dir.writeFile(io, .{ .sub_path = tmp, .data = out.written() }) catch |e| {
            log.warn("{s}: {t}; trust not kept", .{ file_name, e });
            return;
        };
        dir.rename(tmp, dir, file_name, io) catch |e| log.warn("{s}: {t}; trust not kept", .{ file_name, e });
    }
};

/// An absolute path on one line that fits.
/// No `.` or `..` part.
/// A path's separators: `\\` too on Windows (#684 review).
const seps = if (@import("builtin").os.tag == .windows) "/\\" else "/";

/// `path` without its trailing separators, a root keeping its own
/// (`/`, `C:\\`: `C:` alone is drive-relative, #684 review).
fn trimmed(path: []const u8) []const u8 {
    const f = std.mem.trimEnd(u8, path, seps);
    if (f.len == 0) return path[0..@min(path.len, 1)];
    if (f.len == 2 and f[1] == ':' and path.len > 2) return path[0..3];
    return f;
}

fn normal(path: []const u8) bool {
    var parts = std.mem.splitAny(u8, path, seps);
    while (parts.next()) |p| if (std.mem.eql(u8, p, ".") or std.mem.eql(u8, p, "..")) return false;
    return true;
}

fn usable(path: []const u8) bool {
    return path.len >= 1 and path.len <= std.fs.max_path_bytes and std.fs.path.isAbsolute(path) and
        std.mem.indexOfAny(u8, path, "\n\r\x00") == null;
}

const testing = std.testing;

test "trust: a folder trusted trusts those inside it, not its neighbours" {
    var t: Trust = .{};
    defer t.deinit(testing.allocator);
    try t.set(testing.allocator, "/home/u/work/", true);
    try testing.expect(t.trusts("/home/u/work"));
    try testing.expect(t.trusts("/home/u/work/app/src"));
    try testing.expect(!t.trusts("/home/u/workshop"));
    try testing.expect(!t.trusts("/home/u"));
    try t.set(testing.allocator, "/home/u/work", false);
    try testing.expect(!t.trusts("/home/u/work/app"));
}

test "trust: a path with . or .. parts isn't trusted by its text (#444 review)" {
    var t: Trust = .{};
    defer t.deinit(testing.allocator);
    try t.set(testing.allocator, "/t", true);
    try testing.expect(t.trusts("/t/a"));
    try testing.expect(!t.trusts("/t/../evil"));
    try testing.expect(!t.trusts("/t/./a"));
    try testing.expect(!t.trusts("/t/a/.."));
}

test "trust: read back as written; lines that aren't absolute paths left out" {
    var t = try Trust.parse(testing.allocator, "/a\nrelative\n\n/b/c\n/a\n");
    defer t.deinit(testing.allocator);
    try testing.expectEqual(2, t.folders.items.len);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    t.save(testing.allocator, testing.io, tmp.dir);
    var back = try Trust.load(testing.allocator, testing.io, tmp.dir);
    defer back.deinit(testing.allocator);
    try testing.expectEqual(2, back.folders.items.len);
    try testing.expect(back.trusts("/b/c/d") and !back.trusts("/b"));
    // None kept: nothing trusted.
    var none = try Trust.load(testing.allocator, testing.io, (try tmp.dir.createDirPathOpen(testing.io, "empty", .{})));
    defer none.deinit(testing.allocator);
    try testing.expect(!none.trusts("/a"));
}

test "trust: past max the oldest goes" {
    var t: Trust = .{};
    defer t.deinit(testing.allocator);
    var buf: [16]u8 = undefined;
    for (0..max + 1) |i| try t.set(testing.allocator, try std.fmt.bufPrint(&buf, "/f{d}", .{i}), true);
    try testing.expectEqual(max, t.folders.items.len);
    try testing.expect(!t.trusts("/f0") and t.trusts("/f256"));
}

test "trust (#684 review): on Windows a folder trusted trusts those inside it by `\\` too" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var t: Trust = .{};
    defer t.deinit(testing.allocator);
    try t.set(testing.allocator, "C:\\work\\", true);
    try testing.expect(t.trusts("C:\\work"));
    try testing.expect(t.trusts("C:\\work\\src"));
    try testing.expect(t.trusts("C:\\work/src"));
    try testing.expect(!t.trusts("C:\\workshop"));
    try testing.expect(!t.trusts("C:\\work\\..\\other"));
    // A drive's root trusts all of it, and reads back.
    var r: Trust = .{};
    defer r.deinit(testing.allocator);
    try r.set(testing.allocator, "D:\\", true);
    try testing.expectEqual(1, r.folders.items.len);
    try testing.expectEqualStrings("D:\\", r.folders.items[0]);
    try testing.expect(r.trusts("D:\\"));
    try testing.expect(r.trusts("D:\\work\\src"));
    try testing.expect(!r.trusts("C:\\work"));
}
