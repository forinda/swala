// SPDX-License-Identifier: MIT

//! Watching a settings file (config.json, keymap.json) for changes, in
//! every folder it's read from (`layers.zig`): a thread looks at each
//! one's modification time, size and inode every `interval_ms` and, when
//! one changed (or a file came or went), raises a flag and calls `done`
//! (`Ui.wake`); the frame loop `take`s the flag and reloads. The
//! folders must be there when the watch starts.
// ponytail: a file is told apart by its modification time, size and
// inode: a rewrite in place to the same size within one tick of the file
// system's clock goes unseen (a hash of the contents would catch it).
// ponytail: polling, not inotify: a stat a second costs nothing, and
// works on every system and file system; inotify (or kqueue) when
// several files, or quicker reloads, need it.

const std = @import("std");
const Io = std.Io;

pub const Done = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque) void,
};

pub const Watch = struct {
    io: Io,
    dirs: []const Io.Dir,
    name: []const u8,
    interval_ms: i64,
    done: ?Done,
    /// The files as last seen (`stamp`).
    seen: u64,
    /// Instead of `name` in `dirs`: plugins folders (`stampPlugins`).
    roots: []const []const u8 = &.{},
    changed: std.atomic.Value(bool) = .init(false),
    quit: Io.Event = .unset,
    thread: std.Thread = undefined,

    /// Watches `name` in each of `dirs` (all outlive the watch) on a
    /// thread. `seen`: the files as they were when last read (`stamp`
    /// before loading them), so a change made since is seen.
    pub fn start(gpa: std.mem.Allocator, io: Io, dirs: []const Io.Dir, name: []const u8, interval_ms: i64, seen: u64, done: ?Done) (error{OutOfMemory} || std.Thread.SpawnError)!*Watch {
        const w = try gpa.create(Watch);
        errdefer gpa.destroy(w);
        w.* = .{ .io = io, .dirs = dirs, .name = name, .interval_ms = interval_ms, .done = done, .seen = seen };
        w.thread = try std.Thread.spawn(.{}, run, .{w});
        return w;
    }

    /// Watches the plugins folders `roots` (they outlive the watch) on a
    /// thread (#275): a plugin folder come, gone or its `plugin.json`
    /// changed. `seen`: `stampPlugins` when they were last scanned.
    pub fn startPlugins(gpa: std.mem.Allocator, io: Io, roots: []const []const u8, interval_ms: i64, seen: u64, done: ?Done) (error{OutOfMemory} || std.Thread.SpawnError)!*Watch {
        const w = try gpa.create(Watch);
        errdefer gpa.destroy(w);
        w.* = .{ .io = io, .dirs = &.{}, .name = "", .roots = roots, .interval_ms = interval_ms, .done = done, .seen = seen };
        w.thread = try std.Thread.spawn(.{}, run, .{w});
        return w;
    }

    fn now(w: *const Watch) u64 {
        return if (w.roots.len > 0) stampPlugins(w.io, w.roots) else stamp(w.io, w.dirs, w.name);
    }

    /// Stops the thread (at once, not after the interval) and frees `w`.
    pub fn stop(w: *Watch, gpa: std.mem.Allocator) void {
        w.quit.set(w.io);
        w.thread.join();
        gpa.destroy(w);
    }

    /// Whether the file changed since the last `take`.
    pub fn take(w: *Watch) bool {
        return w.changed.swap(false, .acq_rel);
    }

    fn run(w: *Watch) void {
        while (true) {
            w.quit.waitTimeout(w.io, .{ .duration = .{ .raw = .fromMilliseconds(w.interval_ms), .clock = .awake } }) catch |e| switch (e) {
                error.Timeout => {},
                error.Canceled => return,
            };
            if (w.quit.isSet()) return;
            var at = w.now();
            if (at == w.seen) continue;
            // Settled first: an install or update renames folders in
            // steps; one change, told once they stop.
            var tries: u8 = 0;
            while (tries < 10) : (tries += 1) {
                w.quit.waitTimeout(w.io, .{ .duration = .{ .raw = .fromMilliseconds(@min(w.interval_ms, 300)), .clock = .awake } }) catch |e| switch (e) {
                    error.Timeout => {},
                    error.Canceled => return,
                };
                if (w.quit.isSet()) return;
                const again = w.now();
                if (again == at) break;
                at = again;
            }
            w.seen = at;
            w.changed.store(true, .release);
            if (w.done) |d| d.call(d.ctx);
        }
    }
};

/// The plugins folders `roots` as they are now (#275): each plugin
/// folder's name (dot folders left out, as `plugin.scan` does) and its
/// `plugin.json`'s stamp; summed, so the order the folder lists them in
/// doesn't count.
pub fn stampPlugins(io: Io, roots: []const []const u8) u64 {
    var sum: u64 = 0;
    for (roots, 0..) |root, k| {
        var dir = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |e| {
            if (e.name.len == 0 or e.name[0] == '.') continue;
            var h: std.hash.Wyhash = .init(k);
            h.update(e.name);
            var buf: [std.fs.max_name_bytes + 16]u8 = undefined;
            const manifest = std.fmt.bufPrint(&buf, "{s}/plugin.json", .{e.name}) catch continue;
            if (dir.statFile(io, manifest, .{})) |st| {
                h.update(std.mem.asBytes(&st.mtime.nanoseconds));
                h.update(std.mem.asBytes(&st.size));
                h.update(std.mem.asBytes(&st.inode));
            } else |_| h.update("none");
            sum +%= h.final();
        }
    }
    return sum;
}

/// `name` in each of `dirs` as it is now: a hash of each one's
/// modification time, size and inode, or that it isn't there.
pub fn stamp(io: Io, dirs: []const Io.Dir, name: []const u8) u64 {
    var h: std.hash.Wyhash = .init(0);
    for (dirs) |dir| {
        const st = dir.statFile(io, name, .{}) catch {
            h.update("none");
            continue;
        };
        h.update(std.mem.asBytes(&st.mtime.nanoseconds));
        h.update(std.mem.asBytes(&st.size));
        h.update(std.mem.asBytes(&st.inode));
    }
    return h.final();
}

const testing = std.testing;

test "a change to the file raises the flag and calls done; stop is quick" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "config.json", .data = "{}" });
    const Count = struct {
        n: std.atomic.Value(u32) = .init(0),
        fn call(ctx: *anyopaque) void {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            _ = c.n.fetchAdd(1, .monotonic);
        }
    };
    var count: Count = .{};
    const w = try Watch.start(testing.allocator, testing.io, &.{tmp.dir}, "config.json", 5, stamp(testing.io, &.{tmp.dir}, "config.json"), .{ .ctx = &count, .call = Count.call });
    defer w.stop(testing.allocator);
    try testing.expect(!w.take());
    // A new modification time (set, as file systems' clocks can be coarse).
    var f = try tmp.dir.openFile(testing.io, "config.json", .{ .mode = .read_write });
    try f.setTimestamps(testing.io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 } } });
    f.close(testing.io);
    var tries: usize = 0;
    while (!w.take()) : (tries += 1) {
        if (tries > 400) return error.NoChangeSeen;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    // `done` comes after the flag: wait for it too.
    tries = 0;
    while (count.n.load(.monotonic) == 0) : (tries += 1) {
        if (tries > 400) return error.NoCallSeen;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    // Deleted: a change too.
    try tmp.dir.deleteFile(testing.io, "config.json");
    tries = 0;
    while (!w.take()) : (tries += 1) {
        if (tries > 400) return error.NoChangeSeen;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    // A long interval doesn't hold up stop.
    const slow = try Watch.start(testing.allocator, testing.io, &.{tmp.dir}, "config.json", 60_000, 0, null);
    const t0: Io.Timestamp = .now(testing.io, .awake);
    slow.stop(testing.allocator);
    try testing.expect(t0.durationTo(.now(testing.io, .awake)).toNanoseconds() < std.time.ns_per_s);
}

fn waitChange(w: *Watch) !void {
    var tries: usize = 0;
    while (!w.take()) : (tries += 1) {
        if (tries > 400) return error.NoChangeSeen;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
}

test "a change made between loading the file and starting the watch is seen" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "config.json", .data = "{}" });
    const before = stamp(testing.io, &.{tmp.dir}, "config.json"); // taken before the load
    var f = try tmp.dir.openFile(testing.io, "config.json", .{ .mode = .read_write });
    try f.setTimestamps(testing.io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 } } });
    f.close(testing.io);
    const w = try Watch.start(testing.allocator, testing.io, &.{tmp.dir}, "config.json", 5, before, null);
    defer w.stop(testing.allocator);
    try waitChange(w);
}

test "a file replaced with the same modification time is seen when its size differs" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "config.json", .data = "{}" });
    const t: Io.Timestamp = .{ .nanoseconds = 1_000_000_000 };
    var f = try tmp.dir.openFile(testing.io, "config.json", .{ .mode = .read_write });
    try f.setTimestamps(testing.io, .{ .modify_timestamp = .{ .new = t } });
    f.close(testing.io);
    const w = try Watch.start(testing.allocator, testing.io, &.{tmp.dir}, "config.json", 5, stamp(testing.io, &.{tmp.dir}, "config.json"), null);
    defer w.stop(testing.allocator);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "config.json", .data = "{\"tab_width\": 2}" });
    f = try tmp.dir.openFile(testing.io, "config.json", .{ .mode = .read_write });
    try f.setTimestamps(testing.io, .{ .modify_timestamp = .{ .new = t } });
    f.close(testing.io);
    try waitChange(w);
}

test "a change in any of the folders is seen; one in the user's removed too" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "shipped");
    try tmp.dir.createDirPath(testing.io, "user");
    var dirs: [2]Io.Dir = .{ try tmp.dir.openDir(testing.io, "shipped", .{}), try tmp.dir.openDir(testing.io, "user", .{}) };
    defer for (&dirs) |*d| d.close(testing.io);
    try dirs[0].writeFile(testing.io, .{ .sub_path = "config.json", .data = "{}" });
    try dirs[1].writeFile(testing.io, .{ .sub_path = "config.json", .data = "{}" });
    const w = try Watch.start(testing.allocator, testing.io, &dirs, "config.json", 5, stamp(testing.io, &dirs, "config.json"), null);
    defer w.stop(testing.allocator);
    try dirs[1].deleteFile(testing.io, "config.json");
    try waitChange(w);
    try dirs[0].writeFile(testing.io, .{ .sub_path = "config.json", .data = "{ \"tab_width\": 2 }" });
    try waitChange(w);
}

test "stampPlugins (#275): a plugin folder added, removed or its plugin.json changed moves the stamp; a dot folder doesn't" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    const roots: []const []const u8 = &.{ root, "/nowhere/swala/plugins" };
    const empty = stampPlugins(testing.io, roots);
    try tmp.dir.createDirPath(testing.io, ".staging-pets");
    try testing.expectEqual(empty, stampPlugins(testing.io, roots));
    try tmp.dir.createDirPath(testing.io, "pets");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "pets/plugin.json", .data = "{}" });
    const one = stampPlugins(testing.io, roots);
    try testing.expect(one != empty);
    try testing.expectEqual(one, stampPlugins(testing.io, roots));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "pets/plugin.json", .data = "{ }" });
    try testing.expect(stampPlugins(testing.io, roots) != one);
    try tmp.dir.deleteTree(testing.io, "pets");
    try testing.expectEqual(empty, stampPlugins(testing.io, roots));
}
