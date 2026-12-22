// SPDX-License-Identifier: MIT

//! Remotes managed as `git remote` manages them (#454,
//! https://git-scm.com/docs/git-remote): listed with their fetch and push
//! URLs (`fetch.remotes`), added (`remote.<name>.url` and the default
//! fetch refspec `+refs/heads/*:refs/remotes/<name>/*`), renamed (the
//! config section, fetch refspecs into `refs/remotes/<old>/`, branches'
//! `remote` and `pushRemote`, `remote.pushDefault`, and the
//! remote-tracking refs `refs/remotes/<old>/*` moved), removed (its
//! section, the tracking config of branches that follow it, its
//! remote-tracking refs). The config is edited through `config.lock` as
//! git edits it (https://git-scm.com/docs/api-lockfile), its other lines
//! and comments kept; refs through their own locks (`refs.zig`).
//!
//! A remote's config is untrusted: a name or URL that git would read as
//! an option, a remote helper (`<transport>::<address>`, `ext::`), or a
//! URL scheme git hands to a helper program (`git-remote-<scheme>`) is
//! refused before anything is written.
// ponytail: removing drops `refs/remotes/<name>/*` only (git drops what
// the remote's fetch refspecs map into, but refs another remote maps
// too); `url.<base>.insteadOf` isn't applied to the URLs listed; a
// rename moves each ref in turn, `packed-refs` rewritten per ref (a
// remote with tens of thousands of packed refs renames slowly).

const std = @import("std");
const Repo = @import("Repo.zig");
const object = @import("object.zig");
const refs = @import("refs.zig");
const fetch = @import("fetch.zig");
const ssh = @import("ssh.zig");
const git_config = @import("../project/git_config.zig");

const Oid = object.Oid;

pub const Error = refs.Error || error{
    /// No remote of that name.
    NotFound,
    /// Not a URL swala writes into the config (option-like, a remote
    /// helper, a scheme git would hand to another program).
    BadUrl,
};

/// The remotes, by name, with their URLs: `fetch.remotes`.
pub const list = fetch.remotes;

/// The URL pushes go to: `pushurl`, else `url`.
pub fn pushUrl(r: fetch.Remote) []const u8 {
    return r.push_url orelse r.url;
}

/// `url` as shown or handed to agents: for a web URL its whole
/// userinfo as `***` (a token is often the user name:
/// `https://ghp_x@host/r`); for another (SSH) the login kept and a
/// password after it as `***`; controls as `?`; the rest as git has it
/// (not `fetch.displayUrl`: FETCH_HEAD's form drops the user and `.git`
/// too). Only the config ever holds the URL as it is.
pub fn redacted(a: std.mem.Allocator, url: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = url;
    if (std.mem.indexOf(u8, url, "://")) |i| {
        const start = i + 3;
        const slash = std.mem.indexOfScalarPos(u8, url, start, '/') orelse url.len;
        if (std.mem.lastIndexOfScalar(u8, url[start..slash], '@')) |at_rel| {
            const at = start + at_rel;
            const web = std.ascii.startsWithIgnoreCase(url, "http");
            const keep = if (web) start else if (std.mem.indexOfScalar(u8, url[start..at], ':')) |c| start + c + 1 else at;
            if (keep < at) {
                try out.appendSlice(a, url[0..keep]);
                try out.appendSlice(a, "***");
                rest = url[at..];
            }
        }
    }
    try out.appendSlice(a, rest);
    for (out.items) |*c| if (c.* < 0x20 or c.* == 0x7f) {
        c.* = '?';
    };
    return out.items;
}

/// A name `git remote add` takes that needs no quoting in the config:
/// `refs/remotes/<name>/x` a valid ref, no `/`, quote, backslash or
/// space, not starting with `-`.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 200 or name[0] == '-') return false;
    if (std.mem.indexOfAny(u8, name, "/\\\" \t") != null) return false;
    var buf: [256]u8 = undefined;
    return Repo.validRefName(std.fmt.bufPrint(&buf, "refs/remotes/{s}/x", .{name}) catch return false);
}

/// The URL schemes git reaches by itself; any other `<scheme>://` runs
/// `git-remote-<scheme>`.
const schemes = [_][]const u8{ "http", "https", "ssh", "git+ssh", "ssh+git", "git", "file" };

/// Refuses a URL git would run something for, or read as an option:
/// `-…`, controls, spaces at either end, `<transport>::<address>`, a
/// scheme not in `schemes`, an SSH URL `ssh.parseUrl` refuses, a web
/// URL with no host or one starting with `-`.
pub fn checkUrl(url: []const u8) error{BadUrl}!void {
    if (url.len == 0 or url.len > 4096 or url[0] == '-') return error.BadUrl;
    for (url) |c| if (c < 0x20 or c == 0x7f) return error.BadUrl;
    if (std.ascii.isWhitespace(url[0]) or std.ascii.isWhitespace(url[url.len - 1])) return error.BadUrl;
    // `<transport>::<address>`: a remote helper (`ext::` runs a command).
    if (std.mem.indexOf(u8, url, "::")) |at| if (isScheme(url[0..at])) return error.BadUrl;
    if (std.mem.indexOf(u8, url, "://")) |at| {
        const scheme = url[0..at];
        if (isScheme(scheme)) {
            for (schemes) |s| {
                if (std.ascii.eqlIgnoreCase(s, scheme)) break;
            } else return error.BadUrl;
            if (std.ascii.startsWithIgnoreCase(scheme, "http")) {
                const rest = url[at + 3 ..];
                if (rest.len == 0 or rest[0] == '-' or rest[0] == '/') return error.BadUrl;
            }
        }
    }
    _ = ssh.parseUrl(url) catch return error.BadUrl;
}

fn isScheme(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '-' and c != '.') return false;
    return true;
}

/// A remote `name` at `url` added, with the default fetch refspec.
pub fn add(gpa: std.mem.Allocator, repo: *Repo, name: []const u8, url: []const u8) Error!void {
    if (!validName(name)) return error.BadName;
    try checkUrl(url);
    var lock = try refs.takeConfig(repo);
    defer lock.drop(repo);
    const text = try readLocked(repo, &lock);
    defer gpa.free(text);
    if (configured(text, name)) return error.Exists;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try out.appendSlice(gpa, text);
    if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(gpa, '\n');
    try out.print(gpa, "[remote \"{s}\"]\n\turl = ", .{name});
    try refs.writeValue(gpa, &out, url);
    try out.print(gpa, "\n\tfetch = +refs/heads/*:refs/remotes/{s}/*\n", .{name});
    try lock.commit(repo, out.items);
}

/// Remote `old` renamed `new`: its section, its fetch refspecs into
/// `refs/remotes/<old>/`, the branches and push defaults naming it, its
/// remote-tracking refs moved. A failure after a ref moved puts the refs
/// back.
pub fn rename(gpa: std.mem.Allocator, repo: *Repo, old: []const u8, new: []const u8) Error!void {
    if (!validName(old) or !validName(new)) return error.BadName;
    if (std.mem.eql(u8, old, new)) return;
    var lock = try refs.takeConfig(repo);
    defer lock.drop(repo);
    const text = try readLocked(repo, &lock);
    defer gpa.free(text);
    if (!configured(text, old)) return error.NotFound;
    if (configured(text, new)) return error.Exists;
    const out = try edited(gpa, text, .{ .rename = .{ old, new } });
    defer gpa.free(out);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const from = try std.fmt.allocPrint(a, "refs/remotes/{s}/", .{old});
    const to = try std.fmt.allocPrint(a, "refs/remotes/{s}/", .{new});
    const moving = try under(a, repo, from);
    // Every target free before any ref moves.
    for (moving) |r| {
        const target = try std.fmt.allocPrint(a, "{s}{s}", .{ to, r.name[from.len..] });
        if ((repo.resolve(target) catch null) != null or try looseThere(repo, target)) return error.Exists;
    }
    var moved: usize = 0;
    errdefer for (moving[0..moved]) |r| {
        const target = std.fmt.allocPrint(a, "{s}{s}", .{ to, r.name[from.len..] }) catch continue;
        moveRef(repo, target, r.name, r, to, from) catch {};
    };
    for (moving) |r| {
        const target = try std.fmt.allocPrint(a, "{s}{s}", .{ to, r.name[from.len..] });
        try moveRef(repo, r.name, target, r, from, to);
        moved += 1;
    }
    try lock.commit(repo, out);
}

/// Remote `name` removed with its remote-tracking refs and the tracking
/// config of the branches that follow it. The config goes first, as
/// git's: a ref that can't be deleted is left (and said by the error),
/// tracking nothing.
pub fn remove(gpa: std.mem.Allocator, repo: *Repo, name: []const u8) Error!void {
    if (!validName(name)) return error.BadName;
    var lock = try refs.takeConfig(repo);
    defer lock.drop(repo);
    const text = try readLocked(repo, &lock);
    defer gpa.free(text);
    if (!configured(text, name)) return error.NotFound;
    const out = try edited(gpa, text, .{ .remove = name });
    defer gpa.free(out);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const prefix = try std.fmt.allocPrint(arena.allocator(), "refs/remotes/{s}/", .{name});
    const going = try under(arena.allocator(), repo, prefix);
    try lock.commit(repo, out);
    var failed: ?Error = null;
    for (going) |r| refs.deleteRef(repo, r.name, .any) catch |e| {
        failed = e;
    };
    if (failed) |e| return e;
}

/// The config's text read through its lock's path (the lock held).
fn readLocked(repo: *Repo, lock: *refs.FileLock) Error![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(repo.io, lock.path[0..lock.path_len], repo.gpa, .limited(refs.max_config)) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound => repo.gpa.dupe(u8, ""),
        else => error.Unreadable,
    };
}

/// Whether `[remote "<name>"]` has a URL or a fetch refspec (git's
/// `remote_is_configured`).
fn configured(text: []const u8, name: []const u8) bool {
    var buf: [256]u8 = undefined;
    const sec = std.fmt.bufPrint(&buf, "remote \"{s}\"", .{name}) catch return false;
    for ([_][]const u8{ "url", "pushurl", "fetch" }) |k| if (git_config.rawValue(text, sec, k) != null) return true;
    return false;
}

/// A ref under a remote's folder: an object id, or a symbolic ref's
/// target (`refs/remotes/origin/HEAD`).
const Ref = struct { name: []const u8, oid: ?Oid, target: ?[]const u8 };

/// Every ref under `prefix`, loose and packed (a loose one shadowing its
/// packed line), at most `refs.max_refs`.
fn under(a: std.mem.Allocator, repo: *Repo, prefix: []const u8) Error![]const Ref {
    var out: std.ArrayList(Ref) = .empty;
    const folder = try std.fmt.allocPrint(a, "{s}/{s}", .{ repo.common_dir, prefix[0 .. prefix.len - 1] });
    if (std.Io.Dir.cwd().openDir(repo.io, folder, .{ .iterate = true })) |d| {
        var dir = d;
        defer dir.close(repo.io);
        var walker = try dir.walk(a);
        defer walker.deinit();
        while (walker.next(repo.io) catch return error.Unreadable) |e| {
            if (e.kind != .file or std.mem.endsWith(u8, e.basename, ".lock")) continue;
            if (out.items.len >= refs.max_refs) return error.TooLarge;
            const name = try std.fmt.allocPrint(a, "{s}{s}", .{ prefix, e.path });
            if (!Repo.validRefName(name)) continue;
            var buf: [512]u8 = undefined;
            const raw = dir.readFile(repo.io, e.path, &buf) catch continue;
            const t = std.mem.trimEnd(u8, raw, " \t\r\n");
            if (std.mem.startsWith(u8, t, "ref: ")) {
                if (Repo.validRefName(t[5..])) try out.append(a, .{ .name = name, .oid = null, .target = try a.dupe(u8, t[5..]) });
            } else if (object.parseHex(t)) |oid| try out.append(a, .{ .name = name, .oid = oid, .target = null });
        }
    } else |_| {}
    const packed_path = try std.fmt.allocPrint(a, "{s}/packed-refs", .{repo.common_dir});
    const text = std.Io.Dir.cwd().readFileAlloc(repo.io, packed_path, a, .limited(256 << 20)) catch |e| switch (e) {
        error.FileNotFound => return out.items,
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return error.TooLarge,
        else => return error.Unreadable,
    };
    const loose_n = out.items.len;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len < 42 or line[40] != ' ') continue;
        const name = line[41..];
        if (!std.mem.startsWith(u8, name, prefix) or !Repo.validRefName(name)) continue;
        const oid = object.parseHex(line[0..40]) orelse continue;
        const shadowed = for (out.items[0..loose_n]) |r| {
            if (std.mem.eql(u8, r.name, name)) break true;
        } else false;
        if (shadowed) continue;
        if (out.items.len >= refs.max_refs) return error.TooLarge;
        try out.append(a, .{ .name = name, .oid = oid, .target = null });
    }
    return out.items;
}

/// Whether a loose ref file is at `name` (a symbolic ref to nothing
/// resolves to nothing, but is there).
fn looseThere(repo: *Repo, name: []const u8) Error!bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ repo.common_dir, name }) catch return error.BadName;
    _ = std.Io.Dir.cwd().statFile(repo.io, path, .{}) catch return false;
    return true;
}

/// `r` (at `from_name`) moved to `to_name`; a symbolic ref's target under
/// `from` pointed under `to`.
fn moveRef(repo: *Repo, from_name: []const u8, to_name: []const u8, r: Ref, from: []const u8, to: []const u8) Error!void {
    if (r.oid) |oid| {
        try refs.writeRef(repo, to_name, oid, .absent);
        refs.deleteRef(repo, from_name, .{ .is = oid }) catch |e| {
            dropLoose(repo, to_name);
            return e;
        };
        return;
    }
    const target = r.target.?;
    var tb: [600]u8 = undefined;
    const text = if (std.mem.startsWith(u8, target, from))
        std.fmt.bufPrint(&tb, "ref: {s}{s}\n", .{ to, target[from.len..] }) catch return error.BadName
    else
        std.fmt.bufPrint(&tb, "ref: {s}\n", .{target}) catch return error.BadName;
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    var lock = try refs.FileLock.take(repo, std.fmt.bufPrint(&pb, "{s}/{s}", .{ repo.common_dir, to_name }) catch return error.Unwritable);
    defer lock.drop(repo);
    try lock.commit(repo, text);
    refs.deleteRef(repo, from_name, .any) catch |e| {
        dropLoose(repo, to_name);
        return e;
    };
}

/// The loose ref `moveRef` just wrote at `name` deleted under its lock:
/// it has no packed line (the target was checked free), so this needs no
/// `packed-refs.lock`, which may be what failed the move.
fn dropLoose(repo: *Repo, name: []const u8) void {
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&pb, "{s}/{s}", .{ repo.common_dir, name }) catch return;
    var lock = refs.FileLock.take(repo, path) catch return;
    defer lock.drop(repo);
    std.Io.Dir.cwd().deleteFile(repo.io, path) catch {};
}

const Edit = union(enum) {
    rename: [2][]const u8,
    remove: []const u8,
};

/// `text` with the edit made, section by section: the remote's own
/// renamed (its fetch refspecs into `refs/remotes/<old>/` with it) or
/// dropped; in `[branch "…"]` sections `remote` and `pushRemote` naming
/// it renamed, or dropped (`merge` with `remote`); `remote.pushDefault`
/// likewise. Every other line kept as it was.
fn edited(gpa: std.mem.Allocator, text: []const u8, edit: Edit) error{ OutOfMemory, Unsupported }![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var chunk: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 and lines.index == null) break;
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len > 0 and t[0] == '[' and git_config.headerEnd(t) != null) {
            try section(gpa, a, &out, text, chunk.items, edit);
            chunk.clearRetainingCapacity();
        }
        try chunk.append(a, line);
    }
    try section(gpa, a, &out, text, chunk.items, edit);
    return out.toOwnedSlice(gpa);
}

/// One section's lines (its header first; or the lines before any)
/// written with the edit made. A value continued past its line's end (a
/// trailing `\\`) in a section the edit reads is `Unsupported`.
// ponytail: a continued value refused, not read; read logical lines if a
// config with one turns up.
fn section(gpa: std.mem.Allocator, a: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8, chunk: []const []const u8, edit: Edit) error{ OutOfMemory, Unsupported }!void {
    if (chunk.len == 0) return;
    const first = std.mem.trim(u8, chunk[0], " \t\r");
    const end = (if (first.len > 0 and first[0] == '[') git_config.headerEnd(first) else null) orelse return verbatim(gpa, out, chunk);
    const inner = first[1..end];
    const target = switch (edit) {
        .rename => |r| r[0],
        .remove => |n| n,
    };
    const Kind = enum { own, branch, remote };
    const kind: Kind = if (git_config.headerIs(inner, "remote", target))
        .own
    else if (git_config.headerIs(inner, "remote", null))
        .remote
    else if (isBranch(inner))
        .branch
    else
        return verbatim(gpa, out, chunk);
    if (kind == .own and edit == .remove) return;
    for (chunk) |line| {
        const t = std.mem.trimEnd(u8, line, "\r");
        const l = std.mem.trimStart(u8, t, " \t");
        if (l.len > 0 and (l[0] == '#' or l[0] == ';')) continue;
        // An inline comment's own backslash continues nothing (#478
        // review): the line read without it.
        const v = git_config.cutComment(t);
        var n: usize = 0;
        while (n < v.len and v[v.len - 1 - n] == '\\') n += 1;
        if (n % 2 == 1) return error.Unsupported;
    }
    // Which keys go (removing): the branch's `remote` (with `merge`) and
    // `pushRemote` when their last value, over every section of it, names
    // the remote, as git reads them.
    var drop_remote = false;
    var drop_push = false;
    if (edit == .remove and kind == .branch) {
        const sec = try std.fmt.allocPrint(a, "branch \"{s}\"", .{try subOf(a, inner)});
        if (try git_config.get(a, text, sec, "remote")) |v| drop_remote = std.mem.eql(u8, v, target);
        if (try git_config.get(a, text, sec, "pushremote")) |v| drop_push = std.mem.eql(u8, v, target);
    }
    for (chunk, 0..) |line, i| {
        const kv = keyPart(line, i, end);
        // What this line's key becomes: kept (null), dropped or replaced.
        var replace: ?[]const u8 = null;
        var drop = false;
        switch (kind) {
            .own => {
                const new = edit.rename[1];
                if (try valueOf(a, kv, "fetch")) |v| {
                    const from = try std.fmt.allocPrint(a, ":refs/remotes/{s}/", .{target});
                    if (std.mem.indexOf(u8, v, from)) |at| {
                        var spec: std.ArrayList(u8) = .empty;
                        try spec.print(a, "{s}:refs/remotes/{s}/{s}", .{ v[0..at], new, v[at + from.len ..] });
                        replace = try lineOf(a, kv, spec.items);
                    }
                }
            },
            .branch, .remote => for ([_][]const u8{ "remote", "pushremote", "merge", "pushdefault" }) |key| {
                const fits = if (kind == .remote) std.mem.eql(u8, key, "pushdefault") else !std.mem.eql(u8, key, "pushdefault");
                if (!fits) continue;
                const v = (try valueOf(a, kv, key)) orelse continue;
                switch (edit) {
                    .rename => |r| if (!std.mem.eql(u8, key, "merge") and std.mem.eql(u8, v, target)) {
                        replace = try lineOf(a, kv, r[1]);
                    },
                    .remove => drop = if (std.mem.eql(u8, key, "remote") or std.mem.eql(u8, key, "merge"))
                        drop_remote
                    else if (std.mem.eql(u8, key, "pushremote"))
                        drop_push
                    else
                        std.mem.eql(u8, v, target),
                }
            },
        }
        if (i == 0) {
            // The header, renamed for the remote's own; a key after it on
            // its line kept, replaced or dropped.
            if (kind == .own) {
                try out.print(gpa, "[remote \"{s}\"]", .{edit.rename[1]});
                const tail = std.mem.trim(u8, first[end + 1 ..], " \t");
                if (replace == null and tail.len > 0) try out.print(gpa, " {s}", .{tail});
                try out.append(gpa, '\n');
            } else if (replace == null and !drop) {
                try out.appendSlice(gpa, chunk[0]);
                try out.append(gpa, '\n');
            } else {
                try out.appendSlice(gpa, first[0 .. end + 1]);
                try out.append(gpa, '\n');
            }
            if (replace) |r| try out.print(gpa, "\t{s}\n", .{r});
            continue;
        }
        if (drop) continue;
        if (replace) |r| {
            try out.print(gpa, "\t{s}\n", .{r});
            continue;
        }
        try out.appendSlice(gpa, line);
        try out.append(gpa, '\n');
    }
}

fn verbatim(gpa: std.mem.Allocator, out: *std.ArrayList(u8), chunk: []const []const u8) error{OutOfMemory}!void {
    for (chunk) |line| {
        try out.appendSlice(gpa, line);
        try out.append(gpa, '\n');
    }
}

/// `[branch "<any>"]`.
fn isBranch(inner: []const u8) bool {
    const h = std.mem.trim(u8, inner, " \t");
    const q = std.mem.indexOfScalar(u8, h, '"') orelse return false;
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, h[0..q], " \t"), "branch");
}

/// A header's subsection, its escapes read.
fn subOf(a: std.mem.Allocator, inner: []const u8) error{OutOfMemory}![]const u8 {
    const q = std.mem.indexOfScalar(u8, inner, '"') orelse return "";
    var out: std.ArrayList(u8) = .empty;
    var i = q + 1;
    while (i < inner.len and inner[i] != '"') : (i += 1) {
        if (inner[i] == '\\' and i + 1 < inner.len) i += 1;
        try out.append(a, inner[i]);
    }
    return out.items;
}

/// The `key = value` part of a section's line: the header's line past its
/// `]`.
fn keyPart(line: []const u8, i: usize, header_end: usize) []const u8 {
    const t = std.mem.trim(u8, line, " \t\r");
    return if (i == 0) std.mem.trim(u8, t[header_end + 1 ..], " \t") else t;
}

/// `kv`'s value when it sets `key` (case aside), read as git reads it.
fn valueOf(a: std.mem.Allocator, kv: []const u8, key: []const u8) error{OutOfMemory}!?[]const u8 {
    if (kv.len == 0 or kv[0] == '#' or kv[0] == ';') return null;
    const text = try std.fmt.allocPrint(a, "[x]\n{s}\n", .{kv});
    return git_config.get(a, text, "x", key);
}

/// `kv`'s key (as it was spelled) set to `v`.
fn lineOf(a: std.mem.Allocator, kv: []const u8, v: []const u8) error{OutOfMemory}![]const u8 {
    const key = kv[0 .. std.mem.indexOfAny(u8, kv, "= \t") orelse kv.len];
    var line: std.ArrayList(u8) = .empty;
    try line.print(a, "{s} = ", .{key});
    try refs.writeValue(a, &line, v);
    return line.items;
}

// Tests: each against git itself.

const testing = std.testing;

fn git(dir: []const u8, args: []const []const u8) !?[]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(testing.allocator);
    try argv.appendSlice(testing.allocator, &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "init.defaultBranch=main" });
    try argv.appendSlice(testing.allocator, args);
    const res = std.process.run(testing.allocator, testing.io, .{ .argv = argv.items, .cwd = .{ .path = dir } }) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return e,
    };
    defer testing.allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) {
        std.debug.print("git {s}: {s}\n", .{ args[0], res.stderr });
        testing.allocator.free(res.stdout);
        return error.GitFailed;
    }
    return res.stdout;
}

fn gitDo(dir: []const u8, args: []const []const u8) !void {
    testing.allocator.free((try git(dir, args)) orelse return error.SkipZigTest);
}

/// Two identical repositories (`refs.writeBranchRepo`: origin with
/// loose, packed and symbolic refs, main tracking it) with a second
/// remote `up` (a push URL of its own, a branch pushing there) and a
/// comment in the config.
const Twins = struct {
    tmp: testing.TmpDir,
    buf: [2][std.fs.max_path_bytes]u8 = undefined,
    roots: [2][]const u8 = undefined,

    fn init(t: *Twins) !void {
        t.tmp = testing.tmpDir(.{});
        errdefer t.tmp.cleanup();
        for (0..2) |i| {
            const sub = if (i == 0) "git" else "ours";
            if (i == 1) {
                // A copy: the same objects and refs, byte for byte.
                const base = try t.tmp.dir.realPathFile(testing.io, ".", &t.buf[1]);
                const res = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{ "cp", "-a", t.roots[0], "ours" }, .cwd = .{ .path = t.buf[1][0..base] } });
                testing.allocator.free(res.stdout);
                testing.allocator.free(res.stderr);
                if (res.term != .exited or res.term.exited != 0) return error.CopyFailed;
            } else try t.tmp.dir.createDirPath(testing.io, sub);
            const n = try t.tmp.dir.realPathFile(testing.io, sub, &t.buf[i]);
            t.roots[i] = t.buf[i][0..n];
            if (i == 1) break;
            const r = t.roots[i];
            try refs.writeBranchRepo(r);
            try gitDo(r, &.{ "remote", "add", "up", "https://example.com/up.git" });
            try gitDo(r, &.{ "remote", "set-url", "--push", "up", "ssh://git@example.com/up.git" });
            try gitDo(r, &.{ "update-ref", "refs/remotes/up/main", "main" });
            try gitDo(r, &.{ "config", "branch.side.remote", "up" });
            try gitDo(r, &.{ "config", "branch.side.merge", "refs/heads/side" });
            try gitDo(r, &.{ "config", "branch.topic/a.pushRemote", "origin" });
            try gitDo(r, &.{ "config", "remote.pushDefault", "origin" });
            var dir = try std.Io.Dir.cwd().openDir(testing.io, r, .{});
            defer dir.close(testing.io);
            const path = ".git/config";
            const text = try dir.readFileAlloc(testing.io, path, testing.allocator, .limited(1 << 20));
            defer testing.allocator.free(text);
            const with = try std.fmt.allocPrint(testing.allocator, "# kept\n{s}", .{text});
            defer testing.allocator.free(with);
            try dir.writeFile(testing.io, .{ .sub_path = path, .data = with });
        }
    }

    fn deinit(t: *Twins) void {
        t.tmp.cleanup();
    }

    /// What git shows in both, compared.
    fn expectSame(t: *Twins) !void {
        for ([_][]const []const u8{
            &.{ "remote", "-v" },
            &.{ "for-each-ref", "--format=%(refname) %(objectname) %(symref)" },
            &.{ "config", "--list", "--local" },
        }) |args| {
            const want = (try git(t.roots[0], args)).?;
            defer testing.allocator.free(want);
            const got = (try git(t.roots[1], args)).?;
            defer testing.allocator.free(got);
            try testing.expectEqualStrings(want, got);
        }
        const cfg = try std.fmt.allocPrint(testing.allocator, "{s}/.git/config", .{t.roots[1]});
        defer testing.allocator.free(cfg);
        const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, cfg, testing.allocator, .limited(1 << 20));
        defer testing.allocator.free(text);
        try testing.expect(std.mem.startsWith(u8, text, "# kept\n"));
        try gitDo(t.roots[1], &.{ "fsck", "--no-progress" });
    }

    fn open(t: *Twins) !Repo {
        return (try Repo.discover(testing.allocator, testing.io, t.roots[1], .{})).?;
    }
};

test "remotes listed as git remote -v lists them: fetch URL, push URL" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var t: Twins = .{ .tmp = undefined };
    try t.init();
    defer t.deinit();
    var r = try t.open();
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    for (try list(arena.allocator(), &r)) |x| try got.print(testing.allocator, "{s}\t{s} (fetch)\n{s}\t{s} (push)\n", .{ x.name, x.url, x.name, pushUrl(x) });
    const want = (try git(t.roots[1], &.{ "remote", "-v" })).?;
    defer testing.allocator.free(want);
    try testing.expectEqualStrings(want, got.items);
}

test "add: as git remote add writes it; a name taken refused" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var t: Twins = .{ .tmp = undefined };
    try t.init();
    defer t.deinit();
    try gitDo(t.roots[0], &.{ "remote", "add", "fork", "git@example.com:me/x#1.git" });
    var r = try t.open();
    defer r.deinit();
    try add(testing.allocator, &r, "fork", "git@example.com:me/x#1.git");
    try t.expectSame();
    try testing.expectError(error.Exists, add(testing.allocator, &r, "fork", "https://example.com/y.git"));
    try testing.expectError(error.Exists, add(testing.allocator, &r, "origin", "https://example.com/y.git"));
}

test "rename: as git remote rename does it: section, refspec, tracking branches, push remotes, refs (loose, packed, symbolic) moved" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var t: Twins = .{ .tmp = undefined };
    try t.init();
    defer t.deinit();
    try gitDo(t.roots[0], &.{ "remote", "rename", "origin", "upstream" });
    var r = try t.open();
    defer r.deinit();
    try rename(testing.allocator, &r, "origin", "upstream");
    try t.expectSame();
    try testing.expectError(error.NotFound, rename(testing.allocator, &r, "origin", "x"));
    try testing.expectError(error.Exists, rename(testing.allocator, &r, "upstream", "up"));
    try testing.expectError(error.BadName, rename(testing.allocator, &r, "upstream", "a/b"));
}

test "remove: as git remote remove does it: section, refs, tracking config of its branches" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var t: Twins = .{ .tmp = undefined };
    try t.init();
    defer t.deinit();
    try gitDo(t.roots[0], &.{ "remote", "remove", "origin" });
    var r = try t.open();
    defer r.deinit();
    try remove(testing.allocator, &r, "origin");
    try t.expectSame();
    try testing.expectError(error.NotFound, remove(testing.allocator, &r, "origin"));
}

test "a held config.lock: nothing changes" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var t: Twins = .{ .tmp = undefined };
    try t.init();
    defer t.deinit();
    const lock = try std.fmt.allocPrint(testing.allocator, "{s}/.git/config.lock", .{t.roots[1]});
    defer testing.allocator.free(lock);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = lock, .data = "" });
    var r = try t.open();
    defer r.deinit();
    try testing.expectError(error.Locked, add(testing.allocator, &r, "fork", "https://example.com/y.git"));
    try testing.expectError(error.Locked, rename(testing.allocator, &r, "origin", "upstream"));
    try testing.expectError(error.Locked, remove(testing.allocator, &r, "origin"));
    try std.Io.Dir.cwd().deleteFile(testing.io, lock);
    try t.expectSame();
}

test "names and URLs that read as options, remote helpers or other programs' schemes refused" {
    for ([_][]const u8{ "origin", "up-stream", "my.fork", "fork_2" }) |n| try testing.expect(validName(n));
    for ([_][]const u8{ "", "-n", "a/b", "a b", "a\"b", "a\\b", "a..b", ".x", "x.lock", "HEAD@{1}", "a\nb", "a~1", "a:b" }) |n| try testing.expect(!validName(n));
    for ([_][]const u8{ "https://example.com/x.git", "http://example.com/x", "ssh://git@example.com/x.git", "git+ssh://example.com/x", "git://example.com/x", "file:///tmp/r", "git@example.com:me/x.git", "example.com:x", "/tmp/repo", "../repo", "C:/repo", "git@[::1]:repo", "/tmp/a::b" }) |u|
        try checkUrl(u);
    for ([_][]const u8{ "", "-oProxyCommand=touch /tmp/x", "ext::sh -c touch% /tmp/x", "fd::17", "EXT::x", "foo::bar", "foo://x/y", "persistent-https://x/y", "ssh://-oProxyCommand=x/y", "host:-x", "-x:y", "http://-x/", "https://", "a\nb", "a\x00b", " https://x/y", "https://x/y ", "a\x7fb" }) |u| {
        if (checkUrl(u)) |_| {
            std.debug.print("taken: {s}\n", .{u});
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}

test "a URL's password never shown" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        // Web URLs: the whole userinfo (a token is often the user).
        .{ "https://me:hunter2@example.com/s.git", "https://***@example.com/s.git" },
        .{ "https://ghp_x@host/r", "https://***@host/r" },
        .{ "https://ghp_x:x-oauth-basic@host/r", "https://***@host/r" },
        .{ "HTTP://a:b:c@h", "HTTP://***@h" },
        .{ "https://h/p@q", "https://h/p@q" },
        // SSH: the login kept, a password not.
        .{ "ssh://git@host/r", "ssh://git@host/r" },
        .{ "ssh://u:p@host/r", "ssh://u:***@host/r" },
        .{ "ssh://git@h:22/x", "ssh://git@h:22/x" },
        .{ "git@h:x.git", "git@h:x.git" },
        .{ "/tmp/a\x01b", "/tmp/a?b" },
    }) |c| try testing.expectEqualStrings(c[1], try redacted(a, c[0]));
}

/// The testing allocator, never growing in place (as `lsp/Servers.zig`'s):
/// under Zig 0.17.0 whether a list grows in place depends on where the
/// allocator put it, so `checkAllAllocationFailures` counts change run to
/// run (`NondeterministicMemoryUsage`).
const NoResize = struct {
    fn allocator() std.mem.Allocator {
        return .{ .ptr = undefined, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }
    fn alloc(_: *anyopaque, n: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        return testing.allocator.rawAlloc(n, al, ra);
    }
    fn free(_: *anyopaque, m: []u8, al: std.mem.Alignment, ra: usize) void {
        testing.allocator.rawFree(m, al, ra);
    }
};

test "config edits: a key on the header's line, a refspec of its own kept, merge going with remote" {
    const text = "[remote \"origin\"] url = x\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n\tfetch = +refs/tags/*:refs/tags/*\n[branch \"a\"]\n\tmerge = refs/heads/a\n\tremote = origin ; why\n[branch \"b\"] remote = other\n\tmerge = refs/heads/b\n";
    const renamed = try edited(testing.allocator, text, .{ .rename = .{ "origin", "up" } });
    defer testing.allocator.free(renamed);
    try testing.expectEqualStrings("[remote \"up\"] url = x\n\tfetch = +refs/heads/*:refs/remotes/up/*\n\tfetch = +refs/tags/*:refs/tags/*\n[branch \"a\"]\n\tmerge = refs/heads/a\n\tremote = up\n[branch \"b\"] remote = other\n\tmerge = refs/heads/b\n", renamed);
    const removed = try edited(testing.allocator, text, .{ .remove = "origin" });
    defer testing.allocator.free(removed);
    try testing.expectEqualStrings("[branch \"a\"]\n[branch \"b\"] remote = other\n\tmerge = refs/heads/b\n", removed);
    try testing.checkAllAllocationFailures(NoResize.allocator(), struct {
        fn f(a: std.mem.Allocator, t: []const u8) !void {
            a.free(try edited(a, t, .{ .rename = .{ "origin", "up" } }));
        }
    }.f, .{text});
}

test "rename with packed-refs.lock held: nothing left moved, and once it's gone a rename goes" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var t: Twins = .{ .tmp = undefined };
    try t.init();
    defer t.deinit();
    const lock = try std.fmt.allocPrint(testing.allocator, "{s}/.git/packed-refs.lock", .{t.roots[1]});
    defer testing.allocator.free(lock);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = lock, .data = "" });
    var r = try t.open();
    defer r.deinit();
    try testing.expectError(error.Locked, rename(testing.allocator, &r, "origin", "upstream"));
    try std.Io.Dir.cwd().deleteFile(testing.io, lock);
    try t.expectSame();
    try gitDo(t.roots[0], &.{ "remote", "rename", "origin", "upstream" });
    try rename(testing.allocator, &r, "origin", "upstream");
    try t.expectSame();
}

test "remove: a branch's remote as git reads it, its last value across repeated sections" {
    // main and c follow up in the end: kept whole, as git keeps them.
    const kept = "[branch \"main\"]\n\tremote = origin\n\tmerge = refs/heads/main\n[branch \"main\"]\n\tremote = up\n[branch \"c\"]\n\tpushRemote = origin\n[branch \"c\"]\n\tpushRemote = up\n";
    const same = try edited(testing.allocator, kept, .{ .remove = "origin" });
    defer testing.allocator.free(same);
    try testing.expectEqualStrings(kept, same);
    // b follows origin in the end: every remote and merge of it goes.
    const b = try edited(testing.allocator, "[branch \"b\"]\n\tremote = up\n\tmerge = refs/heads/b\n[branch \"b\"]\n\tremote = origin\n\tpushRemote = origin\n", .{ .remove = "origin" });
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("[branch \"b\"]\n[branch \"b\"]\n", b);
}

test "a value continued on the next line (a trailing backslash) in a section the edit touches refused, nothing written" {
    const fetch_cont = "[remote \"origin\"]\n\turl = x\n\tfetch = +refs/heads/*:refs/remotes/ori\\\ngin/*\n";
    try testing.expectError(error.Unsupported, edited(testing.allocator, fetch_cont, .{ .rename = .{ "origin", "up" } }));
    const branch_cont = "[remote \"origin\"]\n\turl = x\n[branch \"main\"]\n\tremote = ori\\\ngin\n\tmerge = refs/heads/main\n";
    try testing.expectError(error.Unsupported, edited(testing.allocator, branch_cont, .{ .remove = "origin" }));
    try testing.expectError(error.Unsupported, edited(testing.allocator, branch_cont, .{ .rename = .{ "origin", "up" } }));
    // An escaped backslash at the end isn't a continuation; another
    // section's continuation isn't touched.
    const fine = "[core]\n\tx = a\\\nb\n[remote \"origin\"]\n\turl = c:\\\\\n";
    const out = try edited(testing.allocator, fine, .{ .rename = .{ "origin", "up" } });
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("[core]\n\tx = a\\\nb\n[remote \"up\"]\n\turl = c:\\\\\n", out);
    // A backslash ending an inline comment continues nothing: renamed,
    // as git renames it (#478 review).
    const commented = "[remote \"origin\"]\n\turl = x\n[branch \"main\"]\n\tremote = origin # was upstream\\\n\tmerge = refs/heads/main\n";
    const renamed = try edited(testing.allocator, commented, .{ .rename = .{ "origin", "up" } });
    defer testing.allocator.free(renamed);
    try testing.expect(std.mem.indexOf(u8, renamed, "[remote \"up\"]") != null);
}
