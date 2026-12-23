// SPDX-License-Identifier: MIT

//! Fetching a remote (#451, https://git-scm.com/docs/git-fetch): its refs
//! listed (`ls-refs` under its refspecs' prefixes), mapped through its
//! refspecs (`remote.<name>.fetch`, `+src:dst` with one `*`), the objects
//! wanted asked for with what we have (`protocol.localHaves`), the pack
//! indexed and stored (`index_pack`), then each ref moved through its lock
//! (`refs.writeRef`, expecting what it was): a new one made, a
//! fast-forward moved, one that isn't moved only with `+` (forced), else
//! refused and said. `FETCH_HEAD` is written as git writes it, the current
//! branch's upstream first and for merging.
//!
//! Tags (#463) as git follows them by default: `refs/tags/` listed too,
//! `include-tag` asked for, and each tag pointing at a commit here once
//! the pack is in written under `refs/tags/` (never moved once there);
//! `remote.<name>.tagOpt` `--tags` fetches every tag (as a
//! `refs/tags/*:refs/tags/*` refspec), `--no-tags` none. A tag already
//! here moves only through a refspec with `+`. Prune (`fetch.prune`,
//! `remote.<name>.prune`): each remote-tracking branch a refspec maps
//! from a branch the remote no longer lists is deleted (`pruned`).
//! Refspecs as git reads them: one with no destination fetched into
//! FETCH_HEAD only, a negative one (`^refs/heads/wip/*`) leaving out
//! what it matches.
//!
//! The transport comes from the URL: `ssh.zig` for SSH URLs, `http.zig`
//! for `http(s)://`, and a remote on this machine (a path, `file://`)
//! through `git-upload-pack` (or `git-receive-pack`) run here over the
//! same pipes as ssh (`ssh.Conn.openLocal`), a relative path from the
//! work tree's top as git takes it.
// ponytail: an annotated tag the server didn't send with include-tag
// isn't fetched in a second round (git's backfill); tags are never
// pruned (`fetch.pruneTags`), nor remote-tracking refs outside
// `refs/remotes/`; `file://` URLs aren't percent-decoded.

const std = @import("std");
const posix = @import("builtin").os.tag != .windows;
const Repo = @import("Repo.zig");
const object = @import("object.zig");
const refs = @import("refs.zig");
const protocol = @import("protocol.zig");
const index_pack = @import("index_pack.zig");
const http = @import("http.zig");
const ssh = @import("ssh.zig");
const git_config = @import("../project/git_config.zig");

const Oid = object.Oid;

pub const Error = error{
    OutOfMemory,
    /// The remote isn't configured, or its URL isn't one swala fetches.
    Unsupported,
    /// Said in `Fetch.why`.
    Failed,
    Cancelled,
};

/// `+src:dst`, each side with at most one `*`; `src` alone (no
/// destination: fetched into FETCH_HEAD only); `^src`, negative.
pub const Refspec = struct {
    force: bool,
    src: []const u8,
    /// Empty: stored nowhere.
    dst: []const u8,
    /// `^src`: what it matches is left out, whichever refspec maps it.
    negative: bool = false,

    pub fn parse(text: []const u8) ?Refspec {
        var t = text;
        const force = t.len > 0 and t[0] == '+';
        if (force) t = t[1..];
        const negative = t.len > 0 and t[0] == '^';
        if (negative) {
            // Only a source, never forced (git refuses both).
            if (force) return null;
            t = t[1..];
        }
        const colon = std.mem.indexOfScalar(u8, t, ':');
        if (negative and colon != null) return null;
        const src = t[0 .. colon orelse t.len];
        const dst = if (colon) |c| t[c + 1 ..] else "";
        if (src.len == 0 or (colon != null and dst.len == 0) or src[0] == '^') return null;
        const stars = std.mem.count(u8, src, "*");
        if (stars > 1) return null;
        if (dst.len > 0 and stars != std.mem.count(u8, dst, "*")) return null;
        if (!std.mem.startsWith(u8, src, "refs/") or (dst.len > 0 and !std.mem.startsWith(u8, dst, "refs/"))) return null;
        // Each side a ref name once its star is a name.
        for ([_][]const u8{ src, dst }) |side| {
            if (side.len == 0) continue;
            var buf: [512]u8 = undefined;
            if (side.len > buf.len) return null;
            _ = std.mem.replace(u8, side, "*", "x", buf[0..side.len]);
            if (!Repo.validRefName(buf[0..side.len])) return null;
        }
        return .{ .force = force, .src = src, .dst = dst, .negative = negative };
    }

    /// The part of `name` its star stands for ("" without a star); null
    /// when `name` doesn't match `pattern`.
    fn starOf(pattern: []const u8, name: []const u8) ?[]const u8 {
        const star = std.mem.indexOfScalar(u8, pattern, '*') orelse
            return if (std.mem.eql(u8, name, pattern)) name[0..0] else null;
        const pre = pattern[0..star];
        const post = pattern[star + 1 ..];
        if (name.len <= pre.len + post.len or !std.mem.startsWith(u8, name, pre) or !std.mem.endsWith(u8, name, post)) return null;
        return name[pre.len .. name.len - post.len];
    }

    /// `pattern` with its star (if any) as `mid`, in `buf`.
    fn fill(buf: []u8, pattern: []const u8, mid: []const u8) ?[]const u8 {
        const star = std.mem.indexOfScalar(u8, pattern, '*') orelse {
            if (pattern.len > buf.len) return null;
            @memcpy(buf[0..pattern.len], pattern);
            return buf[0..pattern.len];
        };
        const out = std.fmt.bufPrint(buf, "{s}{s}{s}", .{ pattern[0..star], mid, pattern[star + 1 ..] }) catch return null;
        return if (Repo.validRefName(out)) out else null;
    }

    pub fn matches(r: Refspec, name: []const u8) bool {
        return starOf(r.src, name) != null;
    }

    /// What `name` maps to, in `buf` ("" when it's stored nowhere); null
    /// when it doesn't match (or the refspec is negative).
    pub fn map(r: Refspec, buf: []u8, name: []const u8) ?[]const u8 {
        if (r.negative) return null;
        const mid = starOf(r.src, name) orelse return null;
        if (r.dst.len == 0) return buf[0..0];
        return fill(buf, r.dst, mid);
    }

    /// The remote's ref a local one came from, in `buf` (for pruning);
    /// null when this refspec doesn't map to it.
    pub fn unmap(r: Refspec, buf: []u8, local: []const u8) ?[]const u8 {
        if (r.negative or r.dst.len == 0) return null;
        const mid = starOf(r.dst, local) orelse return null;
        return fill(buf, r.src, mid);
    }

    /// The prefix `ls-refs` is asked for.
    fn prefix(r: Refspec) []const u8 {
        return r.src[0 .. std.mem.indexOfScalar(u8, r.src, '*') orelse r.src.len];
    }
};

/// Where `name` goes through `specs`: the first that maps it, unless a
/// negative one matches it (as git, whatever their order).
pub fn mapThrough(specs: []const Refspec, buf: []u8, name: []const u8) ?struct { dst: []const u8, force: bool } {
    for (specs) |r| if (r.negative and r.matches(name)) return null;
    for (specs) |r| if (r.map(buf, name)) |d| return .{ .dst = d, .force = r.force };
    return null;
}

/// `remote.<name>.tagOpt`: tags followed (unset), every tag (`--tags`),
/// none (`--no-tags`).
pub const Tags = enum { follow, all, none };

/// The refspec `--tags` stands for.
const all_tags: Refspec = .{ .force = false, .src = "refs/tags/*", .dst = "refs/tags/*" };

pub const Remote = struct {
    name: []const u8,
    url: []const u8,
    /// `remote.<name>.pushurl`, where pushes go when set (#452).
    push_url: ?[]const u8 = null,
    fetch: []const Refspec,
    tags: Tags = .follow,
    /// `remote.<name>.prune`, else the repository's `fetch.prune`; null
    /// when neither is set: `Options.prune` (the user's) then says.
    prune: ?bool = null,
};

/// A config boolean as git reads one; null when it's not one.
pub fn configBool(v: ?[]const u8) ?bool {
    const x = v orelse return null;
    for ([_][]const u8{ "true", "yes", "on", "1" }) |t| if (std.ascii.eqlIgnoreCase(x, t)) return true;
    for ([_][]const u8{ "false", "no", "off", "0", "" }) |t| if (std.ascii.eqlIgnoreCase(x, t)) return false;
    return null;
}

/// The path of a remote on this machine (`file://` or a path); null for
/// any other URL.
pub fn localPath(url: []const u8) ?[]const u8 {
    if (std.ascii.startsWithIgnoreCase(url, "file://")) {
        // Its host empty or localhost, as git takes it; another host's
        // isn't a path here.
        const rest = url["file://".len..];
        if (std.ascii.startsWithIgnoreCase(rest, "localhost/")) return rest["localhost".len..];
        return if (rest.len > 0 and rest[0] == '/') rest else null;
    }
    if (std.mem.indexOf(u8, url, "://") != null) return null;
    const scp = ssh.parseUrl(url) catch return null;
    return if (scp == null) url else null;
}

/// The remotes in the repository's config, by name, in `arena`.
pub fn remotes(arena: std.mem.Allocator, repo: *Repo) Error![]const Remote {
    const text = refs.readConfig(arena, repo) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else &.{};
    var out: std.ArrayList(Remote) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        const head = "[remote \"";
        if (!std.ascii.startsWithIgnoreCase(line, head)) continue;
        const rest = line[head.len..];
        const q = std.mem.indexOfScalar(u8, rest, '"') orelse continue;
        const name = rest[0..q];
        if (name.len == 0 or std.mem.indexOfAny(u8, name, "/\\ ") != null) continue;
        for (out.items) |o| {
            if (std.mem.eql(u8, o.name, name)) break;
        } else {
            const section = try std.fmt.allocPrint(arena, "remote \"{s}\"", .{name});
            const urls = try git_config.all(arena, text, section, "url");
            if (urls.len == 0) continue;
            var specs: std.ArrayList(Refspec) = .empty;
            for (try git_config.all(arena, text, section, "fetch")) |f| if (Refspec.parse(f)) |spec| try specs.append(arena, spec);
            const push = try git_config.all(arena, text, section, "pushurl");
            const tag_opt = try git_config.get(arena, text, section, "tagOpt");
            const tags: Tags = if (tag_opt) |o| (if (std.mem.eql(u8, o, "--tags")) .all else if (std.mem.eql(u8, o, "--no-tags")) .none else .follow) else .follow;
            const prune = configBool(try git_config.get(arena, text, section, "prune")) orelse configBool(try git_config.get(arena, text, "fetch", "prune"));
            try out.append(arena, .{
                .name = name,
                .url = try fromTop(arena, repo, urls[0]),
                .push_url = if (push.len > 0) try fromTop(arena, repo, push[0]) else null,
                .fetch = specs.items,
                .tags = tags,
                .prune = prune,
            });
        }
    }
    std.mem.sort(Remote, out.items, {}, struct {
        fn lt(_: void, a: Remote, b: Remote) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lt);
    return out.items;
}

/// A relative local path made absolute from the work tree's top (the
/// git folder's, bare), as git run there takes it; other URLs as they
/// are.
fn fromTop(arena: std.mem.Allocator, repo: *Repo, url: []const u8) ![]const u8 {
    const path = localPath(url) orelse return url;
    if (path.len == 0 or std.fs.path.isAbsolute(path) or path.ptr != url.ptr) return url;
    return std.fs.path.resolveAlloc(arena, &.{ repo.work_tree orelse repo.git_dir, path });
}

pub const Update = struct {
    /// The local ref ("refs/remotes/origin/main").
    name: []const u8,
    /// The remote's ref it came from.
    from: []const u8,
    old: ?Oid,
    new: Oid,
    how: How,

    /// `refused`: not a fast-forward (a tag that moved) and its refspec
    /// has no `+`; `checked_out`: the branch checked out here or in a
    /// worktree, never fetched into; `pruned`: deleted, its branch gone
    /// from the remote.
    pub const How = enum { created, fast_forward, forced, refused, checked_out, unchanged, pruned };
};

pub const Options = struct {
    ssh: ?ssh.Options = null,
    http: http.Options = .{},
    progress: ?protocol.Progress = null,
    /// Set from another thread to stop the fetch (`Cancelled`).
    cancel: ?*Cancel = null,
    /// A remote on this machine reached (#463 review): only from a
    /// trusted folder, as its config names a repository whose hooks and
    /// config git's own services run and read.
    allow_local: bool = false,
    /// The user's own `fetch.prune` (their git config files), for a
    /// remote whose repository sets none (`Remote.prune`).
    prune: bool = false,
};

/// Stops a fetch from another thread: an HTTP request in flight is
/// cancelled, `ssh` is stopped (SIGTERM on POSIX, `TerminateProcess` on
/// Windows, #464), and it ends `Cancelled` before any ref moves.
pub const Cancel = struct {
    asked: std.atomic.Value(bool) = .init(false),
    /// The running `ssh`: its pid on POSIX, its process handle on Windows
    /// (as an integer); 0 when none.
    pid: std.atomic.Value(Handle) = .init(0),
    /// Held while ssh is stopped or forgotten, so a signal never reaches
    /// a pid reused after ssh is reaped, nor a handle closed by the reap
    /// (it's forgotten before).
    lock: std.atomic.Mutex = .unlocked,

    pub const Handle = if (posix) std.posix.pid_t else usize;

    pub fn cancel(c: *Cancel) void {
        c.hold();
        defer c.lock.unlock();
        c.asked.store(true, .release);
        stop(c.pid.load(.acquire));
    }

    /// The running ssh made known (`std.process.Child.id`); one asked to
    /// stop before it was is stopped now. Under the lock, so a `cancel`
    /// either sees it or is seen here (a store then a load on each side
    /// orders nothing without it, #469).
    pub fn publish(c: *Cancel, id: ?std.process.Child.Id) void {
        c.hold();
        defer c.lock.unlock();
        const h: Handle = if (id) |x| (if (comptime posix) x else @intFromPtr(x)) else 0;
        c.pid.store(h, .release);
        if (c.asked.load(.acquire)) stop(h);
    }

    fn stop(h: Handle) void {
        if (h == 0) return;
        if (comptime posix) {
            if (h > 0) std.posix.kill(h, std.posix.SIG.TERM) catch {};
        } else {
            // As std's `Child.kill` ends one (exit code 1), without the
            // wait: the reap is the fetch's thread's.
            _ = std.os.windows.ntdll.NtTerminateProcess(@ptrFromInt(h), @fromBackingInt(@as(u32, 1)));
        }
    }

    /// The pid forgotten: ssh has exited (and isn't reaped yet).
    pub fn forget(c: *Cancel) void {
        c.hold();
        defer c.lock.unlock();
        c.pid.store(0, .release);
    }

    fn hold(c: *Cancel) void {
        while (!c.lock.tryLock()) std.atomic.spinLoopHint();
    }

    pub fn stopped(c: ?*Cancel) bool {
        return if (c) |x| x.asked.load(.acquire) else false;
    }
};

/// One fetch's outcome: what moved, in `arena`.
pub const Fetch = struct {
    arena: std.heap.ArenaAllocator,
    updates: []const Update = &.{},
    /// Objects received.
    objects: u32 = 0,
    why_buf: [512]u8 = undefined,
    why_len: usize = 0,

    pub fn deinit(f: *Fetch) void {
        f.arena.deinit();
    }

    pub fn why(f: *const Fetch) []const u8 {
        return f.why_buf[0..f.why_len];
    }

    pub fn say(f: *Fetch, comptime fmt: []const u8, args: anytype) void {
        const t = std.fmt.bufPrint(&f.why_buf, fmt, args) catch &f.why_buf;
        f.why_len = t.len;
    }

    pub fn fail(f: *Fetch, comptime fmt: []const u8, args: anytype) Error {
        f.say(fmt, args);
        return error.Failed;
    }
};

/// Fetches `remote` into `repo`. On `Failed`, `out.why()` says why.
pub fn fetch(gpa: std.mem.Allocator, io: std.Io, repo: *Repo, remote: Remote, opts_in: Options, out: *Fetch) Error!void {
    var opts = opts_in;
    if (opts.cancel) |c| opts.http.stop = &c.asked;
    if (Cancel.stopped(opts.cancel)) return error.Cancelled;
    var link = try Link.open(gpa, io, remote.url, .upload_pack, opts, out);
    defer link.close(opts.cancel);
    var s = try protocol.Session.init(gpa);
    defer s.deinit();
    s.readCaps(try link.advertisement(.upload_pack, out)) catch |e| return link.failed(e, s.why(), out, opts.cancel);
    // The refspecs, `--tags`'s with them; the refs under their prefixes
    // (and tags, to follow).
    var specs: std.ArrayList(Refspec) = .empty;
    defer specs.deinit(gpa);
    try specs.appendSlice(gpa, remote.fetch);
    if (remote.tags == .all) try specs.append(gpa, all_tags);
    var prefixes: std.ArrayList([]const u8) = .empty;
    defer prefixes.deinit(gpa);
    for (specs.items) |spec| if (!spec.negative) try prefixes.append(gpa, spec.prefix());
    if (prefixes.items.len == 0) return out.fail("remote {s} has no fetch refspec", .{remote.name});
    if (remote.tags == .follow) try prefixes.append(gpa, "refs/tags/");
    var req: std.Io.Writer.Allocating = .init(gpa);
    defer req.deinit();
    s.writeLsRefs(&req.writer, prefixes.items) catch |e| return link.failed(e, s.why(), out, opts.cancel);
    const listed = s.readLsRefs(try link.command(.upload_pack, req.written(), out)) catch |e| return link.failed(e, s.why(), out, opts.cancel);
    // Each listed ref through the first refspec that maps it.
    const a = out.arena.allocator();
    var updates: std.ArrayList(Update) = .empty;
    var forced: std.ArrayList(bool) = .empty;
    // Tags to follow: not mapped by a refspec, written once what they
    // point at is here.
    var follow: std.ArrayList(protocol.Ref) = .empty;
    for (listed) |ref| {
        const new = ref.oid orelse continue;
        var buf: [512]u8 = undefined;
        const m = mapThrough(specs.items, &buf, ref.name) orelse {
            // Copied into the outcome's arena: the session's is gone once
            // this returns, and updates name these (#463 review).
            if (remote.tags == .follow and std.mem.startsWith(u8, ref.name, "refs/tags/") and !std.mem.endsWith(u8, ref.name, "^{}") and Repo.validRefName(ref.name)) {
                var t = ref;
                t.name = try a.dupe(u8, ref.name);
                t.symref = null;
                try follow.append(a, t);
            }
            continue;
        };
        for (updates.items) |u| {
            if (u.name.len > 0 and std.mem.eql(u8, u.name, m.dst)) break;
        } else {
            try updates.append(a, .{ .name = try a.dupe(u8, m.dst), .from = try a.dupe(u8, ref.name), .old = if (m.dst.len > 0) repo.resolve(m.dst) catch null else null, .new = new, .how = .unchanged });
            try forced.append(a, m.force);
        }
    }
    // A followed tag whose commit is here already but not the tag:
    // wanted itself (as git's find_non_local_tags).
    for (follow.items) |t| if ((repo.has(t.peeled orelse t.oid.?) catch false) and !(repo.has(t.oid.?) catch false)) {
        try updates.append(a, .{ .name = t.name, .from = t.name, .old = repo.resolve(t.name) catch null, .new = t.oid.?, .how = .unchanged });
        try forced.append(a, false);
    };
    // What isn't here yet.
    var wants: std.ArrayList(Oid) = .empty;
    defer wants.deinit(gpa);
    for (updates.items) |u| if (!(repo.has(u.new) catch false)) {
        for (wants.items) |w| {
            if (std.mem.eql(u8, &w, &u.new)) break;
        } else try wants.append(gpa, u.new);
    };
    if (wants.items.len > 0) {
        const haves = protocol.localHaves(gpa, repo, protocol.max_haves) catch &.{};
        defer gpa.free(haves);
        req.clearRetainingCapacity();
        s.include_tag = remote.tags == .follow;
        s.writeFetch(&req.writer, wants.items, haves) catch |e| return link.failed(e, s.why(), out, opts.cancel);
        const pack = s.readFetch(gpa, try link.command(.upload_pack, req.written(), out), opts.progress) catch |e| return link.failed(e, s.why(), out, opts.cancel);
        defer gpa.free(pack);
        var x = index_pack.index(gpa, repo, pack, .{}) catch |e| return out.fail("the pack the remote sent doesn't read ({t})", .{e});
        defer x.deinit(gpa);
        if (Cancel.stopped(opts.cancel)) return error.Cancelled;
        index_pack.store(repo, &x) catch return out.fail("the pack couldn't be written into .git/objects/pack", .{});
        out.objects = x.count;
    }
    // A fresh look at the repository: the new pack in it.
    var fresh = Repo.open(gpa, io, repo.git_dir, repo.work_tree, repo.options) catch return out.fail("the repository couldn't be read again", .{});
    defer fresh.deinit();
    // The followed tags whose commit (and tag) came or was here, and
    // aren't here already.
    for (follow.items) |t| {
        for (updates.items) |u| {
            if (std.mem.eql(u8, u.name, t.name)) break;
        } else if ((fresh.has(t.peeled orelse t.oid.?) catch false) and (fresh.has(t.oid.?) catch false) and (fresh.resolve(t.name) catch null) == null) {
            try updates.append(a, .{ .name = t.name, .from = t.name, .old = null, .new = t.oid.?, .how = .unchanged });
            try forced.append(a, false);
        }
    }
    if (remote.prune orelse opts.prune) try pruned(a, &fresh, remote, listed, &updates, &forced);
    try publish(gpa, &fresh, updates.items, forced.items, opts.cancel, out);
    out.updates = updates.items;
    writeFetchHead(gpa, &fresh, remote, updates.items) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Unwritable => out.fail("the refs were updated, but .git/FETCH_HEAD couldn't be written", .{}),
    };
}

/// Each remote-tracking branch a refspec maps from a branch the remote
/// didn't list, as a `pruned` update (git's `--prune`).
fn pruned(a: std.mem.Allocator, repo: *Repo, remote: Remote, listed: []const protocol.Ref, updates: *std.ArrayList(Update), forced: *std.ArrayList(bool)) Error!void {
    var list = refs.list(repo.gpa, repo) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else {};
    defer list.deinit();
    for (list.remote) |b| {
        var nb: [512]u8 = undefined;
        const local = std.fmt.bufPrint(&nb, "refs/remotes/{s}", .{b.name}) catch continue;
        // Stale when some refspec maps a source here and none of those
        // sources is on the remote any more: another refspec's source
        // still there keeps it (#478 review), as git's prune does.
        var stale_buf: [512]u8 = undefined;
        var stale: ?[]const u8 = null;
        const kept = specs: for (remote.fetch) |spec| {
            var sb: [512]u8 = undefined;
            const src = spec.unmap(&sb, local) orelse continue;
            // Mapped here from that source, not by another refspec first.
            var mb: [512]u8 = undefined;
            const m = mapThrough(remote.fetch, &mb, src) orelse continue;
            if (!std.mem.eql(u8, m.dst, local)) continue;
            for (listed) |r| {
                if (std.mem.eql(u8, r.name, src)) break :specs true;
            }
            if (stale == null and src.len <= stale_buf.len) {
                @memcpy(stale_buf[0..src.len], src);
                stale = stale_buf[0..src.len];
            }
        } else false;
        if (!kept) if (stale) |src| {
            try updates.append(a, .{ .name = try a.dupe(u8, local), .from = try a.dupe(u8, src), .old = b.oid, .new = b.oid, .how = .pruned });
            try forced.append(a, false);
        };
    }
}

/// Each update decided (created, fast-forward, forced, refused), then
/// written through its ref's lock expecting what it was.
fn publish(gpa: std.mem.Allocator, fresh: *Repo, updates: []Update, forced: []const bool, cancel: ?*Cancel, out: *Fetch) Error!void {
    // The branches checked out, here or in any worktree, aren't fetched
    // into (git refuses too: their files would no longer match them).
    const current = checkedOut(out.arena.allocator(), fresh) catch return error.OutOfMemory;
    // Decided first, nothing written: each target there (the pack may not
    // have brought what was asked), each move a fast-forward, forced or
    // refused.
    for (updates, forced) |*u, force| {
        if (u.how == .pruned) continue;
        u.how = .unchanged;
        // A refspec with no destination: FETCH_HEAD only.
        if (u.name.len == 0) continue;
        if (std.mem.startsWith(u8, u.name, "refs/heads/")) for (current) |b| if (std.mem.eql(u8, b, u.name["refs/heads/".len..])) {
            if (u.old == null or !std.mem.eql(u8, &u.old.?, &u.new)) u.how = .checked_out;
            break;
        };
        if (u.how == .checked_out) continue;
        if (u.old) |old| if (std.mem.eql(u8, &old, &u.new)) continue;
        if (!(fresh.has(u.new) catch false)) return out.fail("the remote didn't send {s}'s commit; nothing was updated", .{u.name});
        if (u.old) |old| {
            // A tag never fast-forwards: it moves only when forced.
            const ff = !std.mem.startsWith(u8, u.name, "refs/tags/") and ((refs.isAncestor(gpa, fresh, old, u.new) catch null) orelse false);
            u.how = if (ff) .fast_forward else if (force) .forced else .refused;
        } else u.how = .created;
    }
    // The last point a cancel stops it; from here the refs are written.
    if (Cancel.stopped(cancel)) return error.Cancelled;
    for (updates) |u| switch (u.how) {
        .fast_forward, .forced => refs.writeRef(fresh, u.name, u.new, .{ .is = u.old.? }) catch |e| return out.fail("{s} couldn't be moved ({t})", .{ u.name, e }),
        .created => refs.writeRef(fresh, u.name, u.new, .absent) catch |e| return out.fail("{s} couldn't be made ({t})", .{ u.name, e }),
        .pruned => refs.deleteRef(fresh, u.name, .{ .is = u.old.? }) catch |e| return out.fail("{s} couldn't be pruned ({t})", .{ u.name, e }),
        .refused, .checked_out, .unchanged => {},
    };
}

/// The branches checked out (short names): this work tree's HEAD and
/// each linked worktree's (`<common>/worktrees/<id>/HEAD`), detached
/// ones left out. At most 1024 worktrees read.
fn checkedOut(a: std.mem.Allocator, repo: *Repo) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var hb: [512]u8 = undefined;
    if (repo.work_tree != null) {
        if (repo.head(&hb)) |h| {
            if (h.branch) |b| try out.append(a, try a.dupe(u8, b));
        } else |_| {}
    }
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = std.fmt.bufPrint(&buf, "{s}/worktrees", .{repo.common_dir}) catch return out.items;
    var dir = std.Io.Dir.cwd().openDir(repo.io, dir_path, .{ .iterate = true }) catch return out.items;
    defer dir.close(repo.io);
    var it = dir.iterate();
    var n: usize = 0;
    while (it.next(repo.io) catch null) |e| : (n += 1) {
        if (n >= 1024) break;
        if (e.kind != .directory) continue;
        var hp: [std.fs.max_path_bytes]u8 = undefined;
        const head_path = std.fmt.bufPrint(&hp, "{s}/HEAD", .{e.name}) catch continue;
        var text_buf: [512]u8 = undefined;
        const text = dir.readFile(repo.io, head_path, &text_buf) catch continue;
        const line = std.mem.trim(u8, text, " \t\r\n");
        const prefix = "ref: refs/heads/";
        if (std.mem.startsWith(u8, line, prefix)) try out.append(a, try a.dupe(u8, line[prefix.len..]));
    }
    return out.items;
}

/// `FETCH_HEAD`: a line a ref, `<oid>\t[not-for-merge]\tbranch '<name>'
/// of <url>`; for merging only the current branch's upstream from this
/// remote (none when it has none, as git does with configured refspecs).
fn writeFetchHead(gpa: std.mem.Allocator, repo: *Repo, remote: Remote, updates: []const Update) error{ OutOfMemory, Unwritable }!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var merge: ?[]const u8 = null;
    var hb: [512]u8 = undefined;
    const branch = if (repo.head(&hb)) |h| h.branch else |_| null;
    if (branch) |b| {
        const short = b;
        const config = refs.readConfig(a, repo) catch "";
        const section = try std.fmt.allocPrint(a, "branch \"{s}\"", .{short});
        if (try git_config.get(a, config, section, "remote")) |r| if (std.mem.eql(u8, r, remote.name)) {
            merge = try git_config.get(a, config, section, "merge");
        };
    }
    const url = displayUrl(remote.url);
    var text: std.ArrayList(u8) = .empty;
    for (updates) |u| {
        if (u.how == .pruned) continue;
        const for_merge = if (merge) |m| std.mem.eql(u8, m, u.from) else false;
        const kind, const short = if (std.mem.startsWith(u8, u.from, "refs/heads/"))
            .{ "branch", u.from["refs/heads/".len..] }
        else if (std.mem.startsWith(u8, u.from, "refs/tags/"))
            .{ "tag", u.from["refs/tags/".len..] }
        else
            .{ "", u.from };
        try text.print(a, "{s}\t{s}\t", .{ &object.hex(u.new), if (for_merge) "" else "not-for-merge" });
        if (kind.len > 0) try text.print(a, "{s} '{s}' of {f}\n", .{ kind, short, url }) else try text.print(a, "'{s}' of {f}\n", .{ short, url });
    }
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/FETCH_HEAD", .{repo.git_dir}) catch return error.Unwritable;
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    var rand: [8]u8 = undefined;
    repo.io.random(&rand);
    const tmp = std.fmt.bufPrint(&tmp_buf, "{s}/FETCH_HEAD.{x}", .{ repo.git_dir, rand }) catch return error.Unwritable;
    const cwd = std.Io.Dir.cwd();
    cwd.writeFile(repo.io, .{ .sub_path = tmp, .data = text.items, .flags = .{ .exclusive = true } }) catch {
        cwd.deleteFile(repo.io, tmp) catch {};
        return error.Unwritable;
    };
    cwd.rename(tmp, cwd, path, repo.io) catch {
        cwd.deleteFile(repo.io, tmp) catch {};
        return error.Unwritable;
    };
}

/// The URL as git writes it into FETCH_HEAD: no user or password, no
/// trailing `/` or `.git`.
fn displayUrl(url: []const u8) DisplayUrl {
    return .{ .url = url };
}

const DisplayUrl = struct {
    url: []const u8,
    pub fn format(d: DisplayUrl, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var u = d.url;
        var scheme: []const u8 = "";
        if (std.mem.indexOf(u8, u, "://")) |i| {
            scheme = u[0 .. i + 3];
            u = u[i + 3 ..];
            const slash = std.mem.indexOfScalar(u8, u, '/') orelse u.len;
            if (std.mem.lastIndexOfScalar(u8, u[0..slash], '@')) |at| u = u[at + 1 ..];
        }
        u = std.mem.trimEnd(u8, u, "/");
        if (std.mem.endsWith(u8, u, ".git") and u.len > 4) u = u[0 .. u.len - 4];
        for ([_][]const u8{ scheme, u }) |part| for (part) |c| try w.writeByte(if (c >= 0x20 and c != 0x7f) c else '?');
    }
};

pub const Http = struct {
    remote: http.Remote,
    answer: ?http.Answer = null,
    reader: std.Io.Reader = undefined,

    /// The answer kept (the last one dropped) and read from.
    fn keep(h: *Http, a: http.Answer) *std.Io.Reader {
        if (h.answer) |*old| old.deinit();
        h.answer = a;
        h.reader = .fixed(h.answer.?.body);
        return &h.reader;
    }
};

/// The remote's two sides: HTTP's requests, or one SSH stream (push.zig
/// uses it too). `out` says what failed: a `Fetch` or a `push.Push`.
pub const Link = union(enum) {
    http: Http,
    ssh: *ssh.Conn,

    pub fn open(gpa: std.mem.Allocator, io: std.Io, url: []const u8, service: http.Service, opts: Options, out: anytype) Error!Link {
        if (Cancel.stopped(opts.cancel)) return error.Cancelled;
        // The URL isn't repeated: it may hold a password.
        if (ssh.parseUrl(url) catch return out.fail("the remote's SSH URL isn't one swala takes (its user, host or path starts with - or holds a control character)", .{})) |u| {
            const o = opts.ssh orelse return out.fail("SSH isn't set up here", .{});
            const c = ssh.Conn.open(gpa, io, u, service, o) catch |e| return out.fail("ssh couldn't be started ({t})", .{e});
            if (opts.cancel) |x| x.publish(c.child.id);
            return .{ .ssh = c };
        }
        if (std.ascii.startsWithIgnoreCase(url, "https://") or std.ascii.startsWithIgnoreCase(url, "http://")) {
            var ho = opts.http;
            if (opts.cancel) |c| ho.stop = &c.asked;
            const r = http.Remote.open(gpa, io, url, ho) catch |e| return out.fail("the remote's URL doesn't read ({t})", .{e});
            return .{ .http = .{ .remote = r } };
        }
        // On this machine: git's own service over pipes (#463).
        const path = localPath(url) orelse {
            out.say("the remote's URL isn't one swala reaches (not SSH, HTTP(S), a path or file://)", .{});
            return error.Unsupported;
        };
        if (!opts.allow_local) return out.fail("the remote is a repository on this machine, which runs its own hooks and reads its own config: trust the folder first (Trust Folder)", .{});
        const o = opts.ssh orelse return out.fail("a remote on this machine needs an environment to run git-upload-pack in", .{});
        const c = ssh.Conn.openLocal(gpa, io, path, service, o.environ) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidUrl => out.fail("the remote's path isn't one swala takes (it starts with - or holds a control character)", .{}),
            error.Spawn => out.fail("{s} couldn't be started: is git installed?", .{service.name()}),
        };
        if (opts.cancel) |x| x.publish(c.child.id);
        return .{ .ssh = c };
    }

    pub fn close(l: *Link, cancel: ?*Cancel) void {
        switch (l.*) {
            .http => |*h| {
                if (h.answer) |*a| a.deinit();
                h.remote.deinit();
            },
            .ssh => |c| c.closeThen(if (cancel) |x| x else null),
        }
    }

    pub fn advertisement(l: *Link, service: http.Service, out: anytype) Error!*std.Io.Reader {
        switch (l.*) {
            .http => |*h| {
                const a = h.remote.advertise(service) catch |e| return httpFailed(e, &h.remote, out);
                return h.keep(a);
            },
            .ssh => |c| return c.reader(),
        }
    }

    pub fn command(l: *Link, service: http.Service, body: []const u8, out: anytype) Error!*std.Io.Reader {
        switch (l.*) {
            .http => |*h| {
                const a = h.remote.post(service, body) catch |e| return httpFailed(e, &h.remote, out);
                return h.keep(a);
            },
            .ssh => |c| {
                c.writer().writeAll(body) catch return out.fail("ssh stopped taking the request", .{});
                c.writer().flush() catch return out.fail("ssh stopped taking the request", .{});
                return c.reader();
            },
        }
    }

    fn httpFailed(e: http.Error, r: *http.Remote, out: anytype) Error {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        if (e == error.Cancelled) return error.Cancelled;
        if (r.why().len > 0) return out.fail("{s}", .{r.why()});
        return out.fail("the remote couldn't be reached ({t})", .{e});
    }

    /// The protocol failed: what the server or ssh said.
    pub fn failed(l: *Link, e: anyerror, server_why: []const u8, out: anytype, cancel: ?*Cancel) Error {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        if (Cancel.stopped(cancel)) return error.Cancelled;
        if (server_why.len > 0) return out.fail("{s}", .{server_why});
        switch (l.*) {
            .ssh => |c| {
                c.explain(cancel);
                if (c.why().len > 0) return out.fail("{s}", .{c.why()});
            },
            .http => {},
        }
        return out.fail("the remote's answer didn't read ({t})", .{e});
    }
};

// Tests: a "server" repository reached through a fake `ssh` running
// `git upload-pack` on it.

const testing = std.testing;

fn runOut(dir: []const u8, args: []const []const u8) ![]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(testing.allocator);
    try argv.appendSlice(testing.allocator, &.{ "git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "init.defaultBranch=main", "-c", "commit.gpgSign=false", "-c", "tag.gpgSign=false" });
    try argv.appendSlice(testing.allocator, args);
    var child = std.process.spawn(testing.io, .{ .argv = argv.items, .cwd = .{ .path = dir }, .stdin = .ignore, .stdout = .pipe, .stderr = .ignore }) catch |e|
        return if (e == error.FileNotFound) error.SkipZigTest else e;
    var buf: [4096]u8 = undefined;
    var r = child.stdout.?.readerStreaming(testing.io, &buf);
    const out = try r.interface.allocRemaining(testing.allocator, .limited(1 << 20));
    errdefer testing.allocator.free(out);
    const term = try child.wait(testing.io);
    if (term != .exited or term.exited != 0) return error.GitFailed;
    return out;
}

fn git(dir: []const u8, args: []const []const u8) !void {
    testing.allocator.free(try runOut(dir, args));
}

/// The fake `ssh` (`testdata/fake_ssh.zig`, built by build.zig): runs
/// the remote command's git service here, on every system (#464).
const fake_ssh = @import("build_options").fake_ssh;

/// The environment the fake runs in: git on its PATH.
fn fakeSshEnv() !std.process.Environ.Map {
    if (comptime !posix) return testing.environ.createMap(testing.allocator);
    var env: std.process.Environ.Map = .init(testing.allocator);
    errdefer env.deinit();
    try env.put("PATH", "/usr/local/bin:/usr/bin:/bin");
    return env;
}

const Rig = struct {
    tmp: std.testing.TmpDir,
    buf: [std.fs.max_path_bytes]u8 = undefined,
    root: []const u8 = "",
    srv_buf: [std.fs.max_path_bytes]u8 = undefined,
    srv: []const u8 = "",
    dst_buf: [std.fs.max_path_bytes]u8 = undefined,
    dst: []const u8 = "",
    env: std.process.Environ.Map = undefined,

    fn init(r: *Rig) !void {
        r.tmp = testing.tmpDir(.{});
        r.root = r.buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &r.buf)];
        try r.tmp.dir.createDirPath(testing.io, "srv");
        try r.tmp.dir.createDirPath(testing.io, "dst");
        r.srv = try std.fmt.bufPrint(&r.srv_buf, "{s}/srv", .{r.root});
        r.dst = try std.fmt.bufPrint(&r.dst_buf, "{s}/dst", .{r.root});
        try git(r.srv, &.{ "init", "-q" });
        try r.commit("a", "1");
        try r.commit("a", "2");
        try git(r.srv, &.{ "branch", "side" });
        try r.commit("a", "3");
        try git(r.dst, &.{ "init", "-q" });
        var url_buf: [std.fs.max_path_bytes]u8 = undefined;
        try git(r.dst, &.{ "remote", "add", "origin", try std.fmt.bufPrint(&url_buf, "example.org:{s}", .{r.srv}) });
        r.env = try fakeSshEnv();
    }

    fn deinit(r: *Rig) void {
        r.env.deinit();
        r.tmp.cleanup();
    }

    fn commit(r: *Rig, file: []const u8, text: []const u8) !void {
        var p: [64]u8 = undefined;
        try r.tmp.dir.writeFile(testing.io, .{ .sub_path = try std.fmt.bufPrint(&p, "srv/{s}", .{file}), .data = text });
        try git(r.srv, &.{ "add", "." });
        try git(r.srv, &.{ "commit", "-q", "-m", text });
    }

    fn opts(r: *Rig) Options {
        return .{ .ssh = .{ .program = fake_ssh, .environ = &r.env }, .allow_local = true };
    }

    /// Fetches origin into dst; the updates as text, "how name".
    fn run(r: *Rig, out: *std.ArrayList(u8)) !u32 {
        var repo = (try Repo.discover(testing.allocator, testing.io, r.dst, .{})).?;
        defer repo.deinit();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const list = try remotes(arena.allocator(), &repo);
        try testing.expectEqual(@as(usize, 1), list.len);
        var f: Fetch = .{ .arena = .init(testing.allocator) };
        defer f.deinit();
        fetch(testing.allocator, testing.io, &repo, list[0], r.opts(), &f) catch |e| {
            std.debug.print("why: {s}\n", .{f.why()});
            return e;
        };
        out.clearRetainingCapacity();
        for (f.updates) |u| try out.print(testing.allocator, "{t} {s}\n", .{ u.how, u.name });
        return f.objects;
    }

    fn refsOf(r: *Rig, dir: []const u8) ![]u8 {
        _ = r;
        return runOut(dir, &.{ "for-each-ref", "--format=%(objectname) %(refname:lstrip=2)", "refs/heads", "refs/remotes" });
    }
};

test "refspecs: parsed, mapped by their one star, forced with +" {
    const r = Refspec.parse("+refs/heads/*:refs/remotes/origin/*").?;
    try testing.expect(r.force);
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("refs/remotes/origin/feature/x", r.map(&buf, "refs/heads/feature/x").?);
    try testing.expect(r.map(&buf, "refs/tags/v1") == null);
    const plain = Refspec.parse("refs/heads/main:refs/remotes/origin/main").?;
    try testing.expect(!plain.force);
    try testing.expectEqualStrings("refs/remotes/origin/main", plain.map(&buf, "refs/heads/main").?);
    try testing.expect(plain.map(&buf, "refs/heads/mainx") == null);
    // A side longer than any ref name: refused, not copied.
    const long = "refs/heads/" ++ @as([600]u8, @splat('a'));
    try testing.expect(Refspec.parse(long ++ ":refs/x") == null);
    try testing.expect(Refspec.parse("refs/x:" ++ long) == null);
    for ([_][]const u8{ "", ":refs/x", "refs/*/a/*:refs/x/*", "refs/heads/*:refs/remotes/o/x", "refs/heads/x:refs/remotes/o/*", "refs/heads/*:refs/../*", "^refs/heads/x:refs/y", "+^refs/heads/x", "^" }) |bad|
        try testing.expect(Refspec.parse(bad) == null);
}

test "refspecs (#463): one with no destination, and negative ones, read as git reads them" {
    var buf: [256]u8 = undefined;
    // No destination: fetched, stored nowhere (FETCH_HEAD only).
    const bare = Refspec.parse("refs/heads/*").?;
    try testing.expectEqualStrings("", bare.map(&buf, "refs/heads/x").?);
    try testing.expectEqualStrings("", Refspec.parse("refs/heads/main").?.map(&buf, "refs/heads/main").?);
    // Negative: what it matches is left out, whichever refspec maps it.
    const neg = Refspec.parse("^refs/heads/wip/*").?;
    try testing.expect(neg.negative);
    const specs = [_]Refspec{ Refspec.parse("+refs/heads/*:refs/remotes/origin/*").?, neg, Refspec.parse("^refs/heads/tmp").? };
    try testing.expectEqualStrings("refs/remotes/origin/main", mapThrough(&specs, &buf, "refs/heads/main").?.dst);
    try testing.expect(mapThrough(&specs, &buf, "refs/heads/wip/a") == null);
    try testing.expect(mapThrough(&specs, &buf, "refs/heads/tmp") == null);
    try testing.expectEqualStrings("refs/remotes/origin/tmpx", mapThrough(&specs, &buf, "refs/heads/tmpx").?.dst);
    // Back from a destination to its source, for pruning.
    var back: [256]u8 = undefined;
    try testing.expectEqualStrings("refs/heads/feature/x", specs[0].unmap(&back, "refs/remotes/origin/feature/x").?);
    try testing.expect(specs[0].unmap(&back, "refs/remotes/other/x") == null);
}

test "a first fetch makes the remote's branches, as git's refs; FETCH_HEAD as git writes it; fsck" {
    var rig: Rig = .{ .tmp = undefined };
    try rig.init();
    defer rig.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const n = try rig.run(&out);
    try testing.expect(n > 0);
    try testing.expectEqualStrings("created refs/remotes/origin/main\ncreated refs/remotes/origin/side\n", out.items);
    const want = try runOut(rig.srv, &.{ "for-each-ref", "--format=%(objectname) origin/%(refname:lstrip=2)", "refs/heads" });
    defer testing.allocator.free(want);
    const got = try rig.refsOf(rig.dst);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
    try git(rig.dst, &.{ "fsck", "--no-progress" });
    const fh = try rig.tmp.dir.readFileAlloc(testing.io, "dst/.git/FETCH_HEAD", testing.allocator, .limited(4096));
    defer testing.allocator.free(fh);
    const main = try runOut(rig.srv, &.{ "rev-parse", "main" });
    defer testing.allocator.free(main);
    const side = try runOut(rig.srv, &.{ "rev-parse", "side" });
    defer testing.allocator.free(side);
    var fb: [1024]u8 = undefined;
    const want_fh = try std.fmt.bufPrint(&fb, "{s}\tnot-for-merge\tbranch 'main' of example.org:{s}\n{s}\tnot-for-merge\tbranch 'side' of example.org:{s}\n", .{ std.mem.trimEnd(u8, main, "\n"), rig.srv, std.mem.trimEnd(u8, side, "\n"), rig.srv });
    // No upstream configured: every line not-for-merge, as `git fetch`
    // writes it.
    try testing.expectEqualStrings(want_fh, fh);
    // With main tracking origin/main: its line for merging.
    try git(rig.dst, &.{ "config", "branch.main.remote", "origin" });
    try git(rig.dst, &.{ "config", "branch.main.merge", "refs/heads/main" });
    _ = try rig.run(&out);
    const fh2 = try rig.tmp.dir.readFileAlloc(testing.io, "dst/.git/FETCH_HEAD", testing.allocator, .limited(4096));
    defer testing.allocator.free(fh2);
    try testing.expect(std.mem.indexOf(u8, fh2, "\t\tbranch 'main'") != null and std.mem.indexOf(u8, fh2, "\tnot-for-merge\tbranch 'side'") != null);
}

test "a second fetch: a fast-forward, a forced update with +, refused without; nothing new sends no fetch" {
    var rig: Rig = .{ .tmp = undefined };
    try rig.init();
    defer rig.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    _ = try rig.run(&out);
    try testing.expectEqual(@as(u32, 0), try rig.run(&out));
    try testing.expectEqualStrings("unchanged refs/remotes/origin/main\nunchanged refs/remotes/origin/side\n", out.items);
    // main moves on; side is rewritten (a force-push); a new branch.
    try rig.commit("a", "4");
    try git(rig.srv, &.{ "checkout", "-q", "side" });
    try rig.commit("b", "rewritten");
    try git(rig.srv, &.{ "reset", "-q", "--hard", "HEAD~2" });
    try rig.commit("c", "other");
    try git(rig.srv, &.{ "checkout", "-q", "-b", "new" });
    try git(rig.srv, &.{ "checkout", "-q", "main" });
    _ = try rig.run(&out);
    try testing.expectEqualStrings("fast_forward refs/remotes/origin/main\ncreated refs/remotes/origin/new\nforced refs/remotes/origin/side\n", out.items);
    try git(rig.dst, &.{ "fsck", "--no-progress" });
    // Without +: side's next rewrite refused, its ref left alone.
    try git(rig.dst, &.{ "config", "remote.origin.fetch", "refs/heads/*:refs/remotes/origin/*" });
    try git(rig.srv, &.{ "checkout", "-q", "side" });
    try git(rig.srv, &.{ "reset", "-q", "--hard", "HEAD~1" });
    try rig.commit("d", "again");
    try git(rig.srv, &.{ "checkout", "-q", "main" });
    const before = try runOut(rig.dst, &.{ "rev-parse", "refs/remotes/origin/side" });
    defer testing.allocator.free(before);
    _ = try rig.run(&out);
    try testing.expectEqualStrings("unchanged refs/remotes/origin/main\nunchanged refs/remotes/origin/new\nrefused refs/remotes/origin/side\n", out.items);
    const after = try runOut(rig.dst, &.{ "rev-parse", "refs/remotes/origin/side" });
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(before, after);
}

test "the branch checked out isn't fetched into; pushurl read; a cancelled fetch moves nothing" {
    var rig: Rig = .{ .tmp = undefined };
    try rig.init();
    defer rig.deinit();
    try git(rig.dst, &.{ "config", "remote.origin.pushurl", "example.org:/push" });
    try git(rig.dst, &.{ "config", "--add", "remote.origin.fetch", "+refs/heads/side:refs/heads/main" });
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    _ = try rig.run(&out);
    try testing.expectEqualStrings("created refs/remotes/origin/main\ncreated refs/remotes/origin/side\n", out.items);
    // Mapped by the first refspec only; the second's main, the branch
    // checked out, through a refspec of its own.
    try git(rig.dst, &.{ "config", "--unset-all", "remote.origin.fetch" });
    try git(rig.dst, &.{ "config", "remote.origin.fetch", "+refs/heads/side:refs/heads/main" });
    _ = try rig.run(&out);
    try testing.expectEqualStrings("checked_out refs/heads/main\n", out.items);
    var repo = (try Repo.discover(testing.allocator, testing.io, rig.dst, .{})).?;
    defer repo.deinit();
    try testing.expect((try repo.resolve("refs/heads/main")) == null);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const list = try remotes(arena.allocator(), &repo);
    try testing.expectEqualStrings("example.org:/push", list[0].push_url.?);
    var cancel: Cancel = .{};
    cancel.cancel();
    var o = rig.opts();
    o.cancel = &cancel;
    var f: Fetch = .{ .arena = .init(testing.allocator) };
    defer f.deinit();
    try testing.expectError(error.Cancelled, fetch(testing.allocator, testing.io, &repo, list[0], o, &f));
}

test "the first url is the remote's, as git remote get-url says (#469)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var rig: Rig = .{ .tmp = undefined };
    try rig.init();
    defer rig.deinit();
    try git(rig.dst, &.{ "config", "--add", "remote.origin.url", "example.org:/second" });
    var repo = (try Repo.discover(testing.allocator, testing.io, rig.dst, .{})).?;
    defer repo.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const list = try remotes(arena.allocator(), &repo);
    const want = try runOut(rig.dst, &.{ "remote", "get-url", "origin" });
    defer testing.allocator.free(want);
    try testing.expectEqualStrings(std.mem.trimEnd(u8, want, "\n"), list[0].url);
}

test "publishing: a tip the pack didn't bring is refused before any ref moves; a cancel then moves nothing (#469)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var rig: Rig = .{ .tmp = undefined };
    try rig.init();
    defer rig.deinit();
    var repo = (try Repo.discover(testing.allocator, testing.io, rig.dst, .{})).?;
    defer repo.deinit();
    var f: Fetch = .{ .arena = .init(testing.allocator) };
    defer f.deinit();
    var updates = [_]Update{
        .{ .name = "refs/remotes/origin/a", .from = "refs/heads/a", .old = null, .new = @splat(0x11), .how = .unchanged },
    };
    try testing.expectError(error.Failed, publish(testing.allocator, &repo, &updates, &.{false}, null, &f));
    try testing.expect((try repo.resolve("refs/remotes/origin/a")) == null);
    try testing.expect(std.mem.indexOf(u8, f.why(), "refs/remotes/origin/a") != null);
}

test "a branch checked out in another worktree isn't fetched into (#469)" {
    var rig: Rig = .{ .tmp = undefined };
    try rig.init();
    defer rig.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    _ = try rig.run(&out);
    try git(rig.dst, &.{ "branch", "side", "origin/side" });
    var wt_buf: [std.fs.max_path_bytes]u8 = undefined;
    try git(rig.dst, &.{ "worktree", "add", "-q", try std.fmt.bufPrint(&wt_buf, "{s}/wt", .{rig.root}), "side" });
    try git(rig.srv, &.{ "checkout", "-q", "side" });
    try rig.commit("b", "4");
    try git(rig.dst, &.{ "config", "--unset-all", "remote.origin.fetch" });
    try git(rig.dst, &.{ "config", "remote.origin.fetch", "+refs/heads/side:refs/heads/side" });
    _ = try rig.run(&out);
    try testing.expectEqualStrings("checked_out refs/heads/side\n", out.items);
}

test "FETCH_HEAD not written: said, not a success (#469)" {
    var rig: Rig = .{ .tmp = undefined };
    try rig.init();
    defer rig.deinit();
    try rig.tmp.dir.createDirPath(testing.io, "dst/.git/FETCH_HEAD/x");
    var repo = (try Repo.discover(testing.allocator, testing.io, rig.dst, .{})).?;
    defer repo.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const list = try remotes(arena.allocator(), &repo);
    var f: Fetch = .{ .arena = .init(testing.allocator) };
    defer f.deinit();
    try testing.expectError(error.Failed, fetch(testing.allocator, testing.io, &repo, list[0], rig.opts(), &f));
    try testing.expectEqualStrings("the refs were updated, but .git/FETCH_HEAD couldn't be written", f.why());
}

test "a cancel ends an ssh that won't exit while the link closes; HTTP links carry the cancel; a bad URL isn't repeated (#469)" {
    var rig: Rig = .{ .tmp = undefined };
    try rig.init();
    defer rig.deinit();
    // An ssh that never answers (#464: on Windows too, through
    // TerminateProcess).
    try rig.env.put("FAKE_SSH_MODE", "stuck");
    var o = rig.opts();
    var cancel: Cancel = .{};
    o.cancel = &cancel;
    var f: Fetch = .{ .arena = .init(testing.allocator) };
    defer f.deinit();
    var link = try Link.open(testing.allocator, testing.io, "example.org:/x", .upload_pack, o, &f);
    const t = try std.Thread.spawn(.{}, struct {
        fn run(c: *Cancel) void {
            std.Io.sleep(testing.io, .fromMilliseconds(200), .awake) catch {};
            c.cancel();
        }
    }.run, .{&cancel});
    const start = std.Io.Clock.awake.now(testing.io);
    link.close(&cancel);
    t.join();
    const took = start.durationTo(std.Io.Clock.awake.now(testing.io));
    try testing.expect(took.toMilliseconds() < 10_000);
    // HTTPS: the cancel reaches the request.
    var c2: Cancel = .{};
    var o2 = rig.opts();
    o2.cancel = &c2;
    var l2 = try Link.open(testing.allocator, testing.io, "https://example.org/x.git", .receive_pack, o2, &f);
    try testing.expect(l2.http.remote.opts.stop == &c2.asked);
    l2.close(&c2);
    // A URL that doesn't read is left out of what's said: it may hold a
    // password.
    try testing.expectError(error.Failed, Link.open(testing.allocator, testing.io, "ssh://me:secret@-host/x", .upload_pack, o2, &f));
    try testing.expect(std.mem.indexOf(u8, f.why(), "secret") == null);
}

/// `for-each-ref` of the remote-tracking refs and tags, a remote's HEAD
/// left out (git 2.48+ makes one on fetch).
fn trackedRefs(dir: []const u8) ![]u8 {
    const all = try runOut(dir, &.{ "for-each-ref", "--format=%(objectname) %(refname)", "refs/remotes", "refs/tags" });
    defer testing.allocator.free(all);
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, all, '\n');
    while (lines.next()) |l| if (l.len > 0 and !std.mem.endsWith(u8, l, "/HEAD")) {
        try out.appendSlice(testing.allocator, l);
        try out.append(testing.allocator, '\n');
    };
    return out.toOwnedSlice(testing.allocator);
}

test "a remote on this machine (#463): a path and file:// fetched through git-upload-pack, no ssh" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var rig: Rig = .{ .tmp = undefined };
    try rig.init();
    defer rig.deinit();
    var url_buf: [std.fs.max_path_bytes + 8]u8 = undefined;
    for ([_][]const u8{ rig.srv, try std.fmt.bufPrint(&url_buf, "file://{s}", .{rig.srv}), "../srv" }) |url| {
        try git(rig.dst, &.{ "remote", "set-url", "origin", url });
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        // No ssh at all: a program that isn't there.
        var repo = (try Repo.discover(testing.allocator, testing.io, rig.dst, .{})).?;
        defer repo.deinit();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const list = try remotes(arena.allocator(), &repo);
        var f: Fetch = .{ .arena = .init(testing.allocator) };
        defer f.deinit();
        fetch(testing.allocator, testing.io, &repo, list[0], .{ .ssh = .{ .program = "/nonexistent/ssh", .environ = &rig.env }, .allow_local = true }, &f) catch |e| {
            std.debug.print("{s}: {s}\n", .{ url, f.why() });
            return e;
        };
        const want = try runOut(rig.srv, &.{ "for-each-ref", "--format=%(objectname) origin/%(refname:lstrip=2)", "refs/heads" });
        defer testing.allocator.free(want);
        const got = try rig.refsOf(rig.dst);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(want, got);
    }
    try git(rig.dst, &.{ "fsck", "--no-progress" });
    {
        // Not allowed (an untrusted folder): refused in words, nothing run.
        var repo = (try Repo.discover(testing.allocator, testing.io, rig.dst, .{})).?;
        defer repo.deinit();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const list = try remotes(arena.allocator(), &repo);
        var f: Fetch = .{ .arena = .init(testing.allocator) };
        defer f.deinit();
        var o = rig.opts();
        o.allow_local = false;
        try testing.expectError(error.Failed, fetch(testing.allocator, testing.io, &repo, list[0], o, &f));
        try testing.expect(std.mem.indexOf(u8, f.why(), "trust the folder") != null);
    }
    // A path that isn't a repository: git-upload-pack's words.
    try git(rig.dst, &.{ "remote", "set-url", "origin", "/nonexistent/repo" });
    var repo = (try Repo.discover(testing.allocator, testing.io, rig.dst, .{})).?;
    defer repo.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const list = try remotes(arena.allocator(), &repo);
    var f: Fetch = .{ .arena = .init(testing.allocator) };
    defer f.deinit();
    try testing.expectError(error.Failed, fetch(testing.allocator, testing.io, &repo, list[0], rig.opts(), &f));
    try testing.expect(f.why().len > 0);
}

test "tags and prune (#463): the same refs as git fetch, git fetch --prune --tags and --no-tags" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var rig: Rig = .{ .tmp = undefined };
    try rig.init();
    defer rig.deinit();
    // Tags: annotated on main~1, lightweight on main, annotated on a
    // branch that will go, annotated on a commit no branch has.
    try git(rig.srv, &.{ "tag", "-a", "v1", "-m", "v1", "HEAD~1" });
    try git(rig.srv, &.{ "tag", "light" });
    try git(rig.srv, &.{ "checkout", "-q", "-b", "gone" });
    try rig.commit("g", "gone");
    try git(rig.srv, &.{ "tag", "-a", "far", "-m", "far" });
    try git(rig.srv, &.{ "checkout", "-q", "main" });
    const loose = try runOut(rig.srv, &.{ "commit-tree", "HEAD^{tree}", "-m", "loose" });
    defer testing.allocator.free(loose);
    try git(rig.srv, &.{ "tag", "-a", "loose", "-m", "loose", std.mem.trimEnd(u8, loose, "\n") });
    // git's own clone of the same remote, beside ours.
    try rig.tmp.dir.createDirPath(testing.io, "ref");
    var ref_buf: [std.fs.max_path_bytes]u8 = undefined;
    const ref = try std.fmt.bufPrint(&ref_buf, "{s}/ref", .{rig.root});
    try git(ref, &.{ "init", "-q" });
    try git(ref, &.{ "remote", "add", "origin", rig.srv });
    try git(rig.dst, &.{ "remote", "set-url", "origin", rig.srv });
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const rounds = [_]struct { config: []const []const u8 }{
        // Tags followed: those pointing at what's fetched, not "loose".
        .{ .config = &.{} },
        // The branch gone pruned; every tag fetched.
        .{ .config = &.{ "fetch.prune", "true", "remote.origin.tagOpt", "--tags" } },
        // A new tag, not fetched.
        .{ .config = &.{ "remote.origin.tagOpt", "--no-tags" } },
    };
    for (rounds, 0..) |round, i| {
        if (i == 1) try git(rig.srv, &.{ "branch", "-q", "-D", "gone" });
        if (i == 2) try git(rig.srv, &.{ "tag", "-a", "v2", "-m", "v2" });
        var k: usize = 0;
        while (k < round.config.len) : (k += 2) for ([_][]const u8{ rig.dst, ref }) |d| try git(d, &.{ "config", round.config[k], round.config[k + 1] });
        _ = try rig.run(&out);
        try git(ref, &.{ "fetch", "-q", "origin" });
        const want = try trackedRefs(ref);
        defer testing.allocator.free(want);
        const got = try trackedRefs(rig.dst);
        defer testing.allocator.free(got);
        testing.expectEqualStrings(want, got) catch |e| {
            std.debug.print("round {d}\n", .{i});
            return e;
        };
        if (i == 1) try testing.expect(std.mem.indexOf(u8, out.items, "pruned refs/remotes/origin/gone") != null);
    }
    try git(rig.dst, &.{ "fsck", "--no-progress" });
}

test "localPath (#478 review): file:// with no host or localhost, another host not this machine" {
    try testing.expectEqualStrings("/srv/repo", localPath("file:///srv/repo").?);
    try testing.expectEqualStrings("/srv/repo", localPath("file://localhost/srv/repo").?);
    try testing.expectEqualStrings("/srv/repo", localPath("FILE://LocalHost/srv/repo").?);
    try testing.expectEqual(null, localPath("file://example.org/srv/repo"));
    try testing.expectEqual(null, localPath("file://localhost.example.org/srv/repo"));
    try testing.expectEqualStrings("../srv", localPath("../srv").?);
}

test "prune (#478 review): the user's fetch.prune, under the repository's fetch.prune and remote.<name>.prune" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var rig: Rig = .{ .tmp = undefined };
    try rig.init();
    defer rig.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    _ = try rig.run(&out);
    try git(rig.srv, &.{ "branch", "-q", "-D", "side" });
    var repo = (try Repo.discover(testing.allocator, testing.io, rig.dst, .{})).?;
    defer repo.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // Nothing in the repository: the user's says.
    try testing.expectEqual(null, (try remotes(arena.allocator(), &repo))[0].prune);
    try git(rig.dst, &.{ "config", "remote.origin.prune", "false" });
    const kept = (try remotes(arena.allocator(), &repo))[0];
    try testing.expectEqual(false, kept.prune.?);
    try git(rig.dst, &.{ "config", "--unset", "remote.origin.prune" });
    const list = try remotes(arena.allocator(), &repo);
    var o = rig.opts();
    o.prune = true;
    var f: Fetch = .{ .arena = .init(testing.allocator) };
    defer f.deinit();
    try fetch(testing.allocator, testing.io, &repo, list[0], o, &f);
    for (f.updates) |u| {
        if (u.how == .pruned and std.mem.eql(u8, u.name, "refs/remotes/origin/side")) break;
    } else return error.TestUnexpectedResult;
}

test "prune (#478 review): a tracking ref another refspec's source still makes is kept, as git keeps it" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var rig: Rig = .{ .tmp = undefined };
    try rig.init();
    defer rig.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    _ = try rig.run(&out);
    // refs/archive/* first, then the usual: origin/main comes from
    // refs/heads/main, which is there; refs/archive/main never was.
    try git(rig.dst, &.{ "config", "--unset-all", "remote.origin.fetch" });
    try git(rig.dst, &.{ "config", "--add", "remote.origin.fetch", "+refs/archive/*:refs/remotes/origin/*" });
    try git(rig.dst, &.{ "config", "--add", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*" });
    try git(rig.dst, &.{ "config", "remote.origin.prune", "true" });
    _ = try rig.run(&out);
    const still = try runOut(rig.dst, &.{ "rev-parse", "--verify", "-q", "refs/remotes/origin/main" });
    defer testing.allocator.free(still);
    try testing.expect(still.len > 0);
    // Its source gone too: pruned.
    try git(rig.srv, &.{ "branch", "-q", "-D", "side" });
    _ = try rig.run(&out);
    try testing.expect(std.mem.indexOf(u8, out.items, "refs/remotes/origin/side") != null);
    try testing.expectError(error.GitFailed, git(rig.dst, &.{ "rev-parse", "--verify", "-q", "refs/remotes/origin/side" }));
}

test "tags (#463): one already here is never moved unless its refspec forces it" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var rig: Rig = .{ .tmp = undefined };
    try rig.init();
    defer rig.deinit();
    try git(rig.srv, &.{ "tag", "-a", "v1", "-m", "v1", "HEAD~1" });
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    _ = try rig.run(&out);
    const before = try runOut(rig.dst, &.{ "rev-parse", "refs/tags/v1" });
    defer testing.allocator.free(before);
    try git(rig.srv, &.{ "tag", "-f", "-a", "v1", "-m", "moved" });
    // Followed, and with --tags (no +): left where it is.
    for ([_]?[]const u8{ null, "--tags" }) |opt| {
        if (opt) |o| try git(rig.dst, &.{ "config", "remote.origin.tagOpt", o });
        _ = try rig.run(&out);
        const after = try runOut(rig.dst, &.{ "rev-parse", "refs/tags/v1" });
        defer testing.allocator.free(after);
        try testing.expectEqualStrings(before, after);
    }
    try testing.expect(std.mem.indexOf(u8, out.items, "refused refs/tags/v1") != null);
    // Forced by a refspec of its own: moved.
    try git(rig.dst, &.{ "config", "--add", "remote.origin.fetch", "+refs/tags/*:refs/tags/*" });
    _ = try rig.run(&out);
    const moved = try runOut(rig.dst, &.{ "rev-parse", "refs/tags/v1" });
    defer testing.allocator.free(moved);
    const theirs = try runOut(rig.srv, &.{ "rev-parse", "refs/tags/v1" });
    defer testing.allocator.free(theirs);
    try testing.expectEqualStrings(theirs, moved);
}

test "a cancel before ssh's pid is known ends it once published (#469)" {
    var env = try fakeSshEnv();
    defer env.deinit();
    try env.put("FAKE_SSH_MODE", "stuck");
    var child = try std.process.spawn(testing.io, .{ .argv = &.{fake_ssh}, .environ_map = &env });
    var c: Cancel = .{};
    c.cancel();
    const start = std.Io.Clock.awake.now(testing.io);
    c.publish(child.id.?);
    const term = try child.wait(testing.io);
    // SIGTERM on POSIX; TerminateProcess's exit code 1 on Windows (#464).
    if (comptime posix) try testing.expect(term == .signal) else try testing.expectEqual(std.process.Child.Term{ .exited = 1 }, term);
    try testing.expect(start.durationTo(std.Io.Clock.awake.now(testing.io)).toMilliseconds() < 10_000);
}

/// An allocator that writes 0xaa over what it frees: a slice kept past
/// its owner's end reads as that, not as what it was (#463 review).
const Poison = struct {
    child: std.mem.Allocator,

    fn allocator(p: *Poison) std.mem.Allocator {
        return .{ .ptr = p, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        const p: *Poison = @ptrCast(@alignCast(ctx));
        return p.child.rawAlloc(len, al, ra);
    }
    fn resize(ctx: *anyopaque, mem: []u8, al: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const p: *Poison = @ptrCast(@alignCast(ctx));
        if (!p.child.rawResize(mem, al, new_len, ra)) return false;
        if (new_len < mem.len) @memset(mem[new_len..], 0xaa);
        return true;
    }
    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }
    fn free(ctx: *anyopaque, mem: []u8, al: std.mem.Alignment, ra: usize) void {
        const p: *Poison = @ptrCast(@alignCast(ctx));
        @memset(mem, 0xaa);
        p.child.rawFree(mem, al, ra);
    }
};

test "tags (#463 review): a followed tag's update names outlive the fetch, created or refused" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var rig: Rig = .{ .tmp = undefined };
    try rig.init();
    defer rig.deinit();
    try git(rig.srv, &.{ "tag", "-a", "v1", "-m", "v1", "HEAD~1" });
    var poison: Poison = .{ .child = testing.allocator };
    for ([_][]const u8{ "created", "refused" }) |how| {
        // Second time: v1 moved to a commit here already, its tag object
        // not: wanted itself, then refused (it's here, elsewhere).
        if (std.mem.eql(u8, how, "refused")) try git(rig.srv, &.{ "tag", "-f", "-a", "v1", "-m", "moved", "HEAD~2" });
        var repo = (try Repo.discover(testing.allocator, testing.io, rig.dst, .{})).?;
        defer repo.deinit();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const list = try remotes(arena.allocator(), &repo);
        var f: Fetch = .{ .arena = .init(testing.allocator) };
        defer f.deinit();
        try fetch(poison.allocator(), testing.io, &repo, list[0], rig.opts(), &f);
        var found = false;
        for (f.updates) |u| if (std.mem.eql(u8, u.name, "refs/tags/v1")) {
            try testing.expectEqualStrings("refs/tags/v1", u.from);
            try testing.expectEqualStrings(how, @tagName(u.how));
            found = true;
        };
        try testing.expect(found);
    }
}
