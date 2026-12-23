// SPDX-License-Identifier: MIT

//! Pushing a branch (#452, https://git-scm.com/docs/pack-protocol#_pushing_data_to_a_server,
//! https://git-scm.com/docs/gitprotocol-capabilities): `git-receive-pack`'s
//! protocol (version 0: protocol v2 has no push) over `fetch.Link`'s HTTPS
//! or SSH. The server's refs are read from its advertisement; the update
//! is checked here first, as `git push` does:
//! - not forced: the remote's branch must be an ancestor of ours (else
//!   "pull first");
//! - forced: the remote's branch must be where we last fetched it (our
//!   remote-tracking ref), as `--force-with-lease`: someone else's work
//!   pushed since is never overwritten.
//!
//! The command is sent with `report-status` (needed), `side-band-64k`
//! and `atomic` when offered, then the pack (`pack_write.zig`: what the
//! remote's refs don't reach). The report says each ref's fate; a ref
//! refused is said in words: not a fast-forward, a protected branch, a
//! hook's own message (what it wrote, which comes over side-band 2). On
//! success the remote-tracking ref moves to what was pushed, and a branch
//! with no upstream (Publish) gets one (`branch.<name>.remote`/`.merge`).
//!
//! Tags go as `git push --tags` (`pushTags`), a remote branch is deleted
//! as `git push --delete` with a lease (`deleteBranch`), `push.default`
//! says where a branch goes (`Default`), `push.pushOption`s are sent when
//! the remote takes them (#465).
// ponytail: one branch, or the tags, a push; a tag of a tree or a blob
// fails the tags' push (`pack_write` follows tags to commits); `matching` pushes the one
// branch as `current`, not every namesake; no `pushurl`'s separate fetch
// side.

const std = @import("std");
const log = std.log.scoped(.git);
const Repo = @import("Repo.zig");
const object = @import("object.zig");
const refs = @import("refs.zig");
const pkt = @import("pkt.zig");
const fetch = @import("fetch.zig");
const pack_write = @import("pack_write.zig");
const git_config = @import("../project/git_config.zig");

const Oid = object.Oid;
const zero: Oid = @splat(0);

pub const Error = fetch.Error;

/// At most this many refs read from an advertisement.
pub const max_refs = 100_000;
/// What a server's report and hooks say is kept to this many bytes.
pub const max_said = 4096;

pub const How = enum {
    pushed,
    /// The remote has it already.
    up_to_date,
    /// Not pushed: `why` says why.
    refused,
};

/// `push.default` (https://git-scm.com/docs/git-config#Documentation/git-config.txt-pushdefault):
/// where a branch with an upstream goes.
pub const Default = enum {
    /// To its upstream when that's on the remote pushed to and has its
    /// name; refused when the names differ; else a branch of its name.
    /// Git's default.
    simple,
    /// To a branch of its name.
    current,
    /// To its upstream (git's old name: `tracking`).
    upstream,
    /// Git's pushes every branch with a namesake there; here the one
    /// pushed, as `current`.
    matching,
    /// Nowhere unless told: refused.
    nothing,

    pub fn parse(text: []const u8) ?Default {
        if (std.mem.eql(u8, text, "tracking")) return .upstream;
        return std.meta.stringToEnum(Default, text);
    }
};

pub const Options = struct {
    transport: fetch.Options = .{},
    /// Pushed over the remote's branch, as `--force-with-lease`.
    force: bool = false,
    /// Where a branch goes.
    default: Default = .simple,
    /// `push.pushOption`s: sent when the remote takes `push-options`.
    push_options: []const []const u8 = &.{},
};

/// One push's outcome, in `arena`.
pub const Push = struct {
    arena: std.heap.ArenaAllocator,
    how: How = .refused,
    /// The remote's ref pushed to ("refs/heads/main").
    dst: []const u8 = "",
    /// The branch was given an upstream (Publish).
    published: bool = false,
    /// Objects sent.
    objects: u32 = 0,
    /// Refs the remote updated (a tag push's tags).
    updated: u32 = 0,
    /// Refs not updated: refused here or by the remote.
    rejected: u32 = 0,
    why_buf: [600]u8 = undefined,
    why_len: usize = 0,

    pub fn deinit(p: *Push) void {
        p.arena.deinit();
    }

    /// Why it was refused, or why it failed.
    pub fn why(p: *const Push) []const u8 {
        return p.why_buf[0..p.why_len];
    }

    pub fn say(p: *Push, comptime fmt: []const u8, args: anytype) void {
        const t = std.fmt.bufPrint(&p.why_buf, fmt, args) catch &p.why_buf;
        p.why_len = t.len;
    }

    pub fn fail(p: *Push, comptime fmt: []const u8, args: anytype) Error {
        p.say(fmt, args);
        return error.Failed;
    }

    fn refuse(p: *Push, comptime fmt: []const u8, args: anytype) void {
        p.how = .refused;
        p.say(fmt, args);
    }
};

/// Pushes local branch `branch` ("main") to `remote`: where
/// `opts.default` says (its upstream there, or a branch of its name);
/// one with no upstream is published: pushed under its name, which
/// becomes its upstream.
pub fn pushBranch(gpa: std.mem.Allocator, io: std.Io, repo: *Repo, remote: fetch.Remote, branch: []const u8, opts: Options, out: *Push) Error!void {
    const a = out.arena.allocator();
    if (!refs.validBranchName(branch)) return out.fail("{s} isn't a branch name", .{branch});
    const local_ref = try std.fmt.allocPrint(a, "refs/heads/{s}", .{branch});
    const local = (repo.resolve(local_ref) catch null) orelse return out.fail("{s} has no commits to push", .{branch});
    const config = refs.readConfig(a, repo) catch "";
    const section = try std.fmt.allocPrint(a, "branch \"{s}\"", .{branch});
    const up_remote = try git_config.get(a, config, section, "remote");
    const up_merge = try git_config.get(a, config, section, "merge");
    const publishing = up_remote == null;
    // Its upstream, when that's a branch on this remote.
    const upstream: ?[]const u8 = if (up_remote != null and up_merge != null and std.mem.eql(u8, up_remote.?, remote.name) and std.mem.startsWith(u8, up_merge.?, "refs/heads/") and Repo.validRefName(up_merge.?)) up_merge.? else null;
    out.dst = local_ref;
    // Publish names where it goes (`git push -u <remote> <branch>`):
    // push.default isn't asked.
    if (!publishing) switch (opts.default) {
        .current, .matching => {},
        .nothing => return out.refuse("push.default is nothing, so a push must name where it goes: set push.default to simple to push {s} to its upstream", .{branch}),
        .upstream => out.dst = try a.dupe(u8, upstream orelse return out.refuse("{s}'s upstream isn't a branch on {s} (push.default is upstream): set its upstream, or push.default to current", .{ branch, remote.name })),
        .simple => if (upstream) |u| {
            if (!std.mem.eql(u8, u, local_ref)) return out.refuse("{s}'s upstream is {s}, another name, and push.default simple pushes a branch only to its namesake: set push.default to upstream to push there, or to current to push to {s}", .{ branch, shortHead(u), branch });
        },
    };
    const tracking = try trackingOf(a, remote, out.dst);
    const lease: ?Oid = if (tracking) |t| repo.resolve(t) catch null else null;

    var link = try openLink(gpa, io, remote, opts, out);
    defer link.close(opts.transport.cancel);
    const adv = try advertised(a, &link, opts, out);
    const old: ?Oid = adv.find(out.dst);

    if (old != null and std.mem.eql(u8, &old.?, &local)) {
        out.how = .up_to_date;
        return after(repo, remote, branch, out, tracking, local, lease, publishing);
    }
    if (opts.force) {
        const same = if (old) |o| (if (lease) |l| std.mem.eql(u8, &o, &l) else false) else lease == null;
        if (!same) return out.refuse("{s} on {s} moved since you last fetched it: fetch, look at what's there, then push again", .{ shortHead(out.dst), remote.name });
    } else if (old) |o| {
        const ff = if (repo.has(o) catch false) ((refs.isAncestor(gpa, repo, o, local) catch null) orelse false) else false;
        if (!ff) return out.refuse("{s} on {s} has commits yours doesn't: pull first, then push", .{ shortHead(out.dst), remote.name });
    }
    var fate: [1]?bool = .{null};
    try send(gpa, repo, &link, adv, &.{.{ .dst = out.dst, .old = old, .new = local }}, opts, out, &fate);
    if (fate[0] != true) return;
    out.how = .pushed;
    out.updated = 1;
    return after(repo, remote, branch, out, tracking, local, lease, publishing);
}

/// Every local tag (`refs/tags/*`) the remote lacks pushed (#465), as
/// `git push --tags`: an annotated tag with its tag object and what it
/// points at. One the remote has at another object is refused and left
/// as it is there, as git does without `--force`.
pub fn pushTags(gpa: std.mem.Allocator, io: std.Io, repo: *Repo, remote: fetch.Remote, opts: Options, out: *Push) Error!void {
    const a = out.arena.allocator();
    const tags = refs.tags(a, repo) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else out.fail("the tags couldn't be read ({t})", .{e});
    out.dst = "refs/tags/";
    if (tags.len == 0) {
        out.how = .up_to_date;
        return out.say("there are no tags to push", .{});
    }
    var link = try openLink(gpa, io, remote, opts, out);
    defer link.close(opts.transport.cancel);
    const adv = try advertised(a, &link, opts, out);
    var cmds: std.ArrayList(Command) = .empty;
    var clash: ?[]const u8 = null;
    var not_commit: ?[]const u8 = null;
    for (tags) |t| {
        const full = try std.fmt.allocPrint(a, "refs/tags/{s}", .{t.name});
        if (adv.find(full)) |there| {
            if (std.mem.eql(u8, &there, &t.oid)) continue;
            out.rejected += 1;
            if (clash == null) clash = t.name;
            continue;
        }
        // ponytail: a tag of a tree or blob is left out, the pack planner
        // following tags to commits only; send its objects to push it.
        const peeled = pack_write.peeledCommit(a, repo, t.oid, null) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else out.fail("{s} couldn't be read ({t})", .{ t.name, e });
        if (peeled == null) {
            out.rejected += 1;
            if (not_commit == null) not_commit = t.name;
            continue;
        }
        try cmds.append(a, .{ .dst = full, .old = null, .new = t.oid });
    }
    if (cmds.items.len == 0) {
        if (not_commit) |c| return out.refuse("{s} isn't a tag of a commit: swala pushes only those (push it with git)", .{c});
        if (clash) |c| return out.refuse("{s} is on {s} already, at another object: a tag there isn't moved (delete it there first)", .{ c, remote.name });
        out.how = .up_to_date;
        return;
    }
    const fates = try a.alloc(?bool, cmds.items.len);
    @memset(fates, null);
    try send(gpa, repo, &link, adv, cmds.items, opts, out, fates);
    for (fates) |f| {
        if (f == true) out.updated += 1 else out.rejected += 1;
    }
    if (out.updated == 0) return;
    out.how = .pushed;
    if (not_commit) |c| if (out.why_len == 0) out.say("{s} isn't a tag of a commit: swala pushes only those (push it with git)", .{c});
    if (clash) |c| if (out.why_len == 0) out.say("{s} is on {s} already, at another object: a tag there isn't moved (delete it there first)", .{ c, remote.name });
}

/// `branch` ("feature") deleted on `remote` (#465), as
/// `git push <remote> --delete <branch>`, then our remote-tracking ref
/// for it. Refused unless the remote's branch is still at `confirmed`,
/// the commit the person was asked about (a lease): what's deleted is
/// what was confirmed, however the remote or a fetch moved since.
pub fn deleteBranch(gpa: std.mem.Allocator, io: std.Io, repo: *Repo, remote: fetch.Remote, branch: []const u8, confirmed: Oid, opts: Options, out: *Push) Error!void {
    const a = out.arena.allocator();
    if (!refs.validBranchName(branch)) return out.fail("{s} isn't a branch name", .{branch});
    out.dst = try std.fmt.allocPrint(a, "refs/heads/{s}", .{branch});
    const tracking = try trackingOf(a, remote, out.dst);
    var link = try openLink(gpa, io, remote, opts, out);
    defer link.close(opts.transport.cancel);
    const adv = try advertised(a, &link, opts, out);
    const old = adv.find(out.dst) orelse return out.refuse("{s} has no branch {s} (fetch to see what's there)", .{ remote.name, branch });
    if (!std.mem.eql(u8, &old, &confirmed)) return out.refuse("{s} on {s} moved since you last fetched it: fetch, look at what's there, then delete it", .{ branch, remote.name });
    if (!adv.has("delete-refs")) return out.fail("{s} doesn't take deletes (no delete-refs)", .{remote.name});
    var fate: [1]?bool = .{null};
    try send(gpa, repo, &link, adv, &.{.{ .dst = out.dst, .old = old, .new = null }}, opts, out, &fate);
    if (fate[0] != true) return;
    out.how = .pushed;
    out.updated = 1;
    if (tracking) |t| refs.deleteRef(repo, t, .{ .is = old }) catch |e| switch (e) {
        error.Changed => log.info("deleted; {s} moved meanwhile (a fetch), left as it is", .{t}),
        else => return out.fail("deleted, but {s} couldn't be removed ({t})", .{ t, e }),
    };
}

/// Where a remote-tracking ref ("refs/remotes/origin/feature") comes
/// from, through every remote's fetch refspecs read backwards.
pub const Source = union(enum) {
    found: struct { remote: fetch.Remote, branch: []const u8 },
    /// No refspec maps a branch to it.
    none,
    /// More than one remote branch maps to it: which to delete can't be told.
    ambiguous,
};

pub fn sourceOf(a: std.mem.Allocator, remotes: []const fetch.Remote, tracking: []const u8) error{OutOfMemory}!Source {
    var got: Source = .none;
    var buf: [512]u8 = undefined;
    for (remotes) |r| for (r.fetch) |spec| {
        const back: fetch.Refspec = .{ .force = spec.force, .src = spec.dst, .dst = spec.src };
        const src = back.map(&buf, tracking) orelse continue;
        if (!std.mem.startsWith(u8, src, "refs/heads/")) continue;
        const branch = src["refs/heads/".len..];
        switch (got) {
            .none => got = .{ .found = .{ .remote = r, .branch = try a.dupe(u8, branch) } },
            .found => |f| if (!std.mem.eql(u8, f.remote.name, r.name) or !std.mem.eql(u8, f.branch, branch)) return .ambiguous,
            .ambiguous => unreachable,
        }
    };
    return got;
}

/// Our remote-tracking ref for the remote's `dst`, as its refspecs map it.
fn trackingOf(a: std.mem.Allocator, remote: fetch.Remote, dst: []const u8) error{OutOfMemory}!?[]const u8 {
    var tb: [512]u8 = undefined;
    for (remote.fetch) |spec| if (spec.map(&tb, dst)) |t| return try a.dupe(u8, t);
    return null;
}

/// To the remote's push URL when it has one, as git pushes.
fn openLink(gpa: std.mem.Allocator, io: std.Io, remote: fetch.Remote, opts: Options, out: *Push) Error!fetch.Link {
    return fetch.Link.open(gpa, io, remote.push_url orelse remote.url, .receive_pack, opts.transport, out);
}

fn advertised(a: std.mem.Allocator, link: *fetch.Link, opts: Options, out: *Push) Error!Advert {
    const adv = readAdvert(a, try link.advertisement(.receive_pack, out)) catch |e| return link.failed(e, "", out, opts.transport.cancel);
    if (!adv.has("report-status")) return out.fail("the remote doesn't say what a push did (no report-status): swala doesn't push to it", .{});
    return adv;
}

/// One ref's update: `new` null deletes it.
const Command = struct { dst: []const u8, old: ?Oid, new: ?Oid };

/// `cmds` sent (capabilities on the first; push options when the remote
/// takes them), then the pack of what the new ids reach that the
/// remote's refs don't (none for deletes alone); each command's fate in
/// `fates` (true: done; false: refused, the first said in `out`).
fn send(gpa: std.mem.Allocator, repo: *Repo, link: *fetch.Link, adv: Advert, cmds: []const Command, opts: Options, out: *Push, fates: []?bool) Error!void {
    const a = out.arena.allocator();
    for (opts.push_options) |o| if (o.len > pkt.max_len - 8 or std.mem.indexOfAny(u8, o, "\n\x00") != null)
        return out.fail("a push option can't hold a newline or be that long", .{});
    const options = opts.push_options.len > 0 and adv.has("push-options");
    if (opts.push_options.len > 0 and !options) log.info("push options not sent: the remote doesn't take them", .{});
    if (fetch.Cancel.stopped(opts.transport.cancel)) return error.Cancelled;
    var tips: std.ArrayList(Oid) = .empty;
    for (cmds) |c| if (c.new) |n| try tips.append(a, n);
    const sideband = adv.has("side-band-64k");
    var body: std.Io.Writer.Allocating = .init(gpa);
    defer body.deinit();
    for (cmds, 0..) |c, i| {
        const old = object.hex(c.old orelse zero);
        const new = object.hex(c.new orelse zero);
        if (i == 0) {
            pkt.writeLine(&body.writer, "{s} {s} {s}\x00report-status{s}{s}{s}{s} agent=swala", .{
                &old,
                &new,
                c.dst,
                if (sideband) " side-band-64k" else "",
                // Git asks for atomic only when told: one ref is atomic anyway.
                if (cmds.len == 1 and adv.has("atomic")) " atomic" else "",
                if (tips.items.len < cmds.len) " delete-refs" else "",
                if (options) " push-options" else "",
            }) catch return error.OutOfMemory;
        } else pkt.writeLine(&body.writer, "{s} {s} {s}", .{ &old, &new, c.dst }) catch return error.OutOfMemory;
    }
    pkt.flush(&body.writer) catch return error.OutOfMemory;
    if (options) {
        for (opts.push_options) |o| pkt.writeLine(&body.writer, "{s}", .{o}) catch return error.OutOfMemory;
        pkt.flush(&body.writer) catch return error.OutOfMemory;
    }
    if (tips.items.len > 0) {
        var plan = pack_write.objects(gpa, repo, tips.items, adv.oids) catch |e| return out.fail("what to push couldn't be read ({t})", .{e});
        defer plan.deinit(gpa);
        out.objects = @intCast(plan.list.len);
        var pack: std.ArrayList(u8) = .empty;
        defer pack.deinit(gpa);
        pack_write.write(gpa, repo, &plan, &pack) catch |e| return out.fail("the pack couldn't be written ({t})", .{e});
        body.writer.writeAll(pack.items) catch return error.OutOfMemory;
    }
    if (fetch.Cancel.stopped(opts.transport.cancel)) return error.Cancelled;
    const answer = link.command(.receive_pack, body.written(), out) catch |e| return interrupted(e, opts.transport.cancel, out);
    const dsts = try a.alloc([]const u8, cmds.len);
    for (cmds, dsts) |c, *d| d.* = c.dst;
    readReportMany(answer, sideband, dsts, out, opts.transport.progress, fates) catch |e| switch (e) {
        error.Failed, error.Cancelled, error.Unsupported => return interrupted(e, opts.transport.cancel, out),
        error.OutOfMemory => return e,
    };
}

/// A push stopped (Cancel) once its request went: whether the remote took
/// it can't be told, said so rather than as a failure (#469).
fn interrupted(e: Error, cancel: ?*fetch.Cancel, out: *Push) Error {
    if (e == error.OutOfMemory or !fetch.Cancel.stopped(cancel)) return e;
    return out.fail("stopped while the remote answered: it may have taken the push; fetch to see", .{});
}

/// Once the remote has it: our remote-tracking ref there, and Publish's
/// upstream.
fn after(repo: *Repo, remote: fetch.Remote, branch: []const u8, out: *Push, tracking: ?[]const u8, local: Oid, lease: ?Oid, publishing: bool) Error!void {
    // Only from what it was when the push read it: a fetch since saw the
    // remote later than this push did, and its answer stands (#469).
    if (tracking) |t| refs.writeRef(repo, t, local, if (lease) |l| .{ .is = l } else .absent) catch |e| switch (e) {
        error.Changed, error.Exists => log.info("pushed; {s} moved meanwhile (a fetch), left as it is", .{t}),
        else => return out.fail("pushed, but {s} couldn't be moved ({t})", .{ t, e }),
    };
    if (publishing and std.mem.startsWith(u8, out.dst, "refs/heads/")) {
        refs.setUpstream(repo, branch, remote.name, out.dst["refs/heads/".len..]) catch |e| return out.fail("pushed, but {s} couldn't be set to track it ({t})", .{ branch, e });
        out.published = true;
    }
}

fn shortHead(name: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, name, "refs/heads/")) name["refs/heads/".len..] else name;
}

/// A receive-pack advertisement: its refs and capabilities.
const Advert = struct {
    names: []const []const u8,
    oids: []const Oid,
    caps: []const u8,

    fn find(ad: Advert, name: []const u8) ?Oid {
        for (ad.names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return ad.oids[i];
        return null;
    }

    fn has(ad: Advert, cap: []const u8) bool {
        var it = std.mem.tokenizeScalar(u8, ad.caps, ' ');
        while (it.next()) |c| if (std.mem.eql(u8, c, cap) or (std.mem.startsWith(u8, c, cap) and c.len > cap.len and c[cap.len] == '=')) return true;
        return false;
    }
};

fn readAdvert(a: std.mem.Allocator, r: *std.Io.Reader) !Advert {
    const buf = try a.alloc(u8, pkt.max_len);
    var names: std.ArrayList([]const u8) = .empty;
    var oids: std.ArrayList(Oid) = .empty;
    var caps: []const u8 = "";
    var first = true;
    while (true) {
        const line = switch (try pkt.read(r, buf)) {
            .flush => break,
            .data => |d| pkt.text(d),
            else => return error.Malformed,
        };
        if (first and std.mem.startsWith(u8, line, "version ")) continue;
        if (std.mem.startsWith(u8, line, "ERR ")) return error.Malformed;
        var rest = line;
        if (first) {
            first = false;
            const nul = std.mem.indexOfScalar(u8, rest, 0) orelse return error.Malformed;
            caps = try a.dupe(u8, rest[nul + 1 ..]);
            rest = rest[0..nul];
        }
        if (rest.len < 42 or rest[40] != ' ') return error.Malformed;
        const oid = object.parseHex(rest[0..40]) orelse return error.Malformed;
        const name = rest[41..];
        if (std.mem.eql(u8, name, "capabilities^{}")) continue;
        if (names.items.len >= max_refs) return error.Malformed;
        try oids.append(a, oid);
        // `.have`: an object it has (an alternate's), no ref.
        try names.append(a, if (std.mem.eql(u8, name, ".have")) "" else try a.dupe(u8, name));
    }
    return .{ .names = names.items, .oids = oids.items, .caps = caps };
}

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

fn expectSame(a: []const u8, ra: []const u8, b: []const u8, rb: []const u8) !void {
    const x = try runOut(a, &.{ "rev-parse", ra });
    defer testing.allocator.free(x);
    const y = try runOut(b, &.{ "rev-parse", rb });
    defer testing.allocator.free(y);
    try testing.expectEqualStrings(x, y);
}

const fake_ssh =
    \\#!/bin/sh
    \\for last; do :; done
    \\exec sh -c "$last"
    \\
;

/// A bare "server", a clone of it to push from (`me`), and another
/// (`them`) pushing in between, all through a fake `ssh`.
const Rig = struct {
    tmp: std.testing.TmpDir,
    buf: [std.fs.max_path_bytes]u8 = undefined,
    root: []const u8 = "",
    srv_buf: [std.fs.max_path_bytes]u8 = undefined,
    srv: []const u8 = "",
    me_buf: [std.fs.max_path_bytes]u8 = undefined,
    me: []const u8 = "",
    them_buf: [std.fs.max_path_bytes]u8 = undefined,
    them: []const u8 = "",
    prog_buf: [std.fs.max_path_bytes]u8 = undefined,
    env: std.process.Environ.Map = undefined,
    n: u32 = 0,
    /// What a delete was asked about; null: our remote-tracking ref.
    confirmed: ?Oid = null,

    fn init(r: *Rig) !void {
        if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
        r.tmp = testing.tmpDir(.{});
        r.root = r.buf[0..try r.tmp.dir.realPathFile(testing.io, ".", &r.buf)];
        r.srv = try std.fmt.bufPrint(&r.srv_buf, "{s}/srv.git", .{r.root});
        r.me = try std.fmt.bufPrint(&r.me_buf, "{s}/me", .{r.root});
        r.them = try std.fmt.bufPrint(&r.them_buf, "{s}/them", .{r.root});
        try git(r.root, &.{ "init", "-q", "--bare", r.srv });
        var url_buf: [std.fs.max_path_bytes]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "example.org:{s}", .{r.srv});
        try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "fake-ssh", .data = fake_ssh, .flags = .{ .permissions = .executable_file } });
        var cmd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cmd = try std.fmt.bufPrint(&cmd_buf, "core.sshCommand={s}/fake-ssh", .{r.root});
        try git(r.root, &.{ "init", "-q", r.them });
        try git(r.them, &.{ "config", "core.sshCommand", cmd["core.sshCommand=".len..] });
        try git(r.them, &.{ "remote", "add", "origin", url });
        try r.commitIn(r.them, "first");
        try git(r.them, &.{ "push", "-q", "origin", "main" });
        try git(r.root, &.{ "-c", cmd, "clone", "-q", url, r.me });
        try git(r.me, &.{ "config", "core.sshCommand", cmd["core.sshCommand=".len..] });
        r.env = .init(testing.allocator);
        try r.env.put("PATH", "/usr/local/bin:/usr/bin:/bin");
    }

    fn deinit(r: *Rig) void {
        r.env.deinit();
        r.tmp.cleanup();
    }

    fn commitIn(r: *Rig, dir: []const u8, msg: []const u8) !void {
        r.n += 1;
        var p: [std.fs.max_path_bytes]u8 = undefined;
        var d: [16]u8 = undefined;
        const path = try std.fmt.bufPrint(&p, "{s}/f{d}", .{ dir, r.n });
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = try std.fmt.bufPrint(&d, "{d}\n", .{r.n}) });
        try git(dir, &.{ "add", "." });
        try git(dir, &.{ "commit", "-q", "-m", msg });
    }

    fn push(r: *Rig, branch: []const u8, force: bool, out: *Push) !void {
        return r.run(.branch, branch, .{ .force = force }, out);
    }

    const What = enum { branch, tags, delete };

    /// `what` done from `me` to origin with `opts` (its transport the
    /// fake ssh).
    fn run(r: *Rig, what: What, branch: []const u8, opts: Options, out: *Push) !void {
        var repo = (try Repo.discover(testing.allocator, testing.io, r.me, .{})).?;
        defer repo.deinit();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const list = try fetch.remotes(arena.allocator(), &repo);
        const prog = try std.fmt.bufPrint(&r.prog_buf, "{s}/fake-ssh", .{r.root});
        var o = opts;
        o.transport = .{ .ssh = .{ .program = prog, .environ = &r.env } };
        (switch (what) {
            .branch => pushBranch(testing.allocator, testing.io, &repo, list[0], branch, o, out),
            .tags => pushTags(testing.allocator, testing.io, &repo, list[0], o, out),
            .delete => deleteBranch(testing.allocator, testing.io, &repo, list[0], branch, r.confirmed orelse blk: {
                var tb: [256]u8 = undefined;
                break :blk (try repo.resolve(try std.fmt.bufPrint(&tb, "refs/remotes/origin/{s}", .{branch}))) orelse zero;
            }, o, out),
        }) catch |e| {
            // A failure a test expects stays quiet: a passing run prints nothing.
            if (e != error.Failed) std.debug.print("why: {s}\n", .{out.why()});
            return e;
        };
    }
};

test "a fast-forward pushed; then nothing to push; the remote fscks, our remote-tracking ref follows" {
    var r: Rig = .{ .tmp = undefined };
    try r.init();
    defer r.deinit();
    try r.commitIn(r.me, "mine");
    try r.commitIn(r.me, "more");
    var p: Push = .{ .arena = .init(testing.allocator) };
    defer p.deinit();
    try r.push("main", false, &p);
    try testing.expectEqual(How.pushed, p.how);
    try testing.expectEqualStrings("refs/heads/main", p.dst);
    try testing.expect(!p.published);
    try testing.expectEqual(@as(u32, 6), p.objects); // 2 commits, 2 trees, 2 blobs
    try expectSame(r.me, "main", r.srv, "main");
    try expectSame(r.me, "main", r.me, "refs/remotes/origin/main");
    try git(r.srv, &.{ "fsck", "--strict", "--no-progress" });
    var q: Push = .{ .arena = .init(testing.allocator) };
    defer q.deinit();
    try r.push("main", false, &q);
    try testing.expectEqual(How.up_to_date, q.how);
}

test "Publish: a branch with no upstream pushed under its name and made to track it" {
    var r: Rig = .{ .tmp = undefined };
    try r.init();
    defer r.deinit();
    try git(r.me, &.{ "checkout", "-q", "-b", "feature" });
    try r.commitIn(r.me, "feature");
    var p: Push = .{ .arena = .init(testing.allocator) };
    defer p.deinit();
    try r.push("feature", false, &p);
    try testing.expectEqual(How.pushed, p.how);
    try testing.expect(p.published);
    try expectSame(r.me, "feature", r.srv, "feature");
    try expectSame(r.me, "feature", r.me, "refs/remotes/origin/feature");
    const up = try runOut(r.me, &.{ "rev-parse", "--abbrev-ref", "feature@{upstream}" });
    defer testing.allocator.free(up);
    try testing.expectEqualStrings("origin/feature\n", up);
    try git(r.srv, &.{ "fsck", "--strict", "--no-progress" });
}

test "not a fast-forward: refused, pull first; forced: over what we fetched only (with lease)" {
    var r: Rig = .{ .tmp = undefined };
    try r.init();
    defer r.deinit();
    try r.commitIn(r.them, "theirs");
    try git(r.them, &.{ "push", "-q", "origin", "main" });
    try r.commitIn(r.me, "mine");
    var p: Push = .{ .arena = .init(testing.allocator) };
    defer p.deinit();
    try r.push("main", false, &p);
    try testing.expectEqual(How.refused, p.how);
    try testing.expect(std.mem.indexOf(u8, p.why(), "pull first") != null);
    try expectSame(r.them, "main", r.srv, "main");
    // Forced, but we never fetched theirs: refused, theirs kept.
    var q: Push = .{ .arena = .init(testing.allocator) };
    defer q.deinit();
    try r.push("main", true, &q);
    try testing.expectEqual(How.refused, q.how);
    try testing.expect(std.mem.indexOf(u8, q.why(), "fetch") != null);
    try expectSame(r.them, "main", r.srv, "main");
    // Fetched: forced over it.
    try git(r.me, &.{ "fetch", "-q", "origin" });
    var f: Push = .{ .arena = .init(testing.allocator) };
    defer f.deinit();
    try r.push("main", true, &f);
    try testing.expectEqual(How.pushed, f.how);
    try expectSame(r.me, "main", r.srv, "main");
    try git(r.srv, &.{ "fsck", "--strict", "--no-progress" });
}

test "a push goes to the remote's pushurl when it has one; a quoted upstream names where (#469)" {
    var r: Rig = .{ .tmp = undefined };
    try r.init();
    defer r.deinit();
    var b2: [std.fs.max_path_bytes]u8 = undefined;
    const srv2 = try std.fmt.bufPrint(&b2, "{s}/srv2.git", .{r.root});
    try git(r.root, &.{ "clone", "-q", "--bare", r.srv, srv2 });
    var ub: [std.fs.max_path_bytes]u8 = undefined;
    try git(r.me, &.{ "config", "remote.origin.pushurl", try std.fmt.bufPrint(&ub, "example.org:{s}", .{srv2}) });
    // Its upstream written quoted, as another tool might: main → release.
    try git(r.me, &.{ "config", "branch.main.merge", "refs/heads/release" });
    var cfg_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cfg = try std.fmt.bufPrint(&cfg_buf, "{s}/.git/config", .{r.me});
    const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, cfg, testing.allocator, .limited(1 << 16));
    defer testing.allocator.free(text);
    const quoted = try std.mem.replaceOwned(u8, testing.allocator, text, "merge = refs/heads/release", "merge = \"refs/heads/release\"");
    defer testing.allocator.free(quoted);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = cfg, .data = quoted });
    try r.commitIn(r.me, "mine");
    var p: Push = .{ .arena = .init(testing.allocator) };
    defer p.deinit();
    try r.run(.branch, "main", .{ .default = .upstream }, &p);
    try testing.expectEqualStrings("refs/heads/release", p.dst);
    try expectSame(r.me, "main", srv2, "release");
    const there = try runOut(r.srv, &.{ "for-each-ref", "refs/heads/release" });
    defer testing.allocator.free(there);
    try testing.expectEqualStrings("", there);
}

test "a hook's refusal is said in its own words" {
    var r: Rig = .{ .tmp = undefined };
    try r.init();
    defer r.deinit();
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "srv.git/hooks/pre-receive", .data = "#!/bin/sh\necho 'Pushes to main need a review: open a pull request.' >&2\nexit 1\n", .flags = .{ .permissions = .executable_file } });
    try r.commitIn(r.me, "mine");
    var p: Push = .{ .arena = .init(testing.allocator) };
    defer p.deinit();
    try r.push("main", false, &p);
    try testing.expectEqual(How.refused, p.how);
    if (std.mem.indexOf(u8, p.why(), "Pushes to main need a review: open a pull request.") == null) {
        std.debug.print("why: {s}\n", .{p.why()});
        return error.TestUnexpectedResult;
    }
    try testing.expect(std.mem.indexOf(u8, p.why(), "hook") != null);
}

test "reports: each prefix and byte flip of a recorded answer reads or is refused, never past its end" {
    const answer = "000eunpack ok\n0017ok refs/heads/main\n0000";
    var buf: [256]u8 = undefined;
    var p: Push = .{ .arena = .init(testing.allocator) };
    defer p.deinit();
    for (0..answer.len + 1) |n| {
        var r: std.Io.Reader = .fixed(answer[0..n]);
        _ = readReport(&r, false, "refs/heads/main", &p) catch continue;
    }
    for (0..answer.len) |i| for (0..8) |bit| {
        @memcpy(buf[0..answer.len], answer);
        buf[i] ^= @as(u8, 1) << @intCast(bit);
        var r: std.Io.Reader = .fixed(buf[0..answer.len]);
        _ = readReport(&r, false, "refs/heads/main", &p) catch continue;
    };
    var ok: std.Io.Reader = .fixed(answer);
    try testing.expect(try readReport(&ok, false, "refs/heads/main", &p));
    var ng: std.Io.Reader = .fixed("000eunpack ok\n0028ng refs/heads/main non-fast-forward\n0000");
    try testing.expect(!try readReport(&ng, false, "refs/heads/main", &p));
    try testing.expect(std.mem.indexOf(u8, p.why(), "pull first") != null);
}

test "reports: a tag push's report sized by the refs asked for, not a fixed MiB: 10,000 long names each ok (#478)" {
    const gpa = testing.allocator;
    var p: Push = .{ .arena = .init(gpa) };
    defer p.deinit();
    const a = p.arena.allocator();
    const n = 10_000;
    const dsts = try a.alloc([]const u8, n);
    var inner: std.Io.Writer.Allocating = .init(gpa);
    defer inner.deinit();
    try pkt.writeLine(&inner.writer, "unpack ok", .{});
    for (dsts, 0..) |*d, i| {
        d.* = try std.fmt.allocPrint(a, "refs/tags/{d:0>110}", .{i});
        try pkt.writeLine(&inner.writer, "ok {s}", .{d.*});
    }
    try pkt.flush(&inner.writer);
    try testing.expect(inner.written().len > 1 << 20);
    // Side-band 1 in pieces, then the flush that ends it.
    var outer: std.Io.Writer.Allocating = .init(gpa);
    defer outer.deinit();
    var piece: [60000]u8 = undefined;
    var rest = inner.written();
    while (rest.len > 0) {
        const k = @min(rest.len, piece.len - 1);
        piece[0] = 1;
        @memcpy(piece[1 .. k + 1], rest[0..k]);
        try pkt.write(&outer.writer, piece[0 .. k + 1]);
        rest = rest[k..];
    }
    try pkt.flush(&outer.writer);
    const fates = try a.alloc(?bool, n);
    @memset(fates, null);
    var r: std.Io.Reader = .fixed(outer.written());
    try readReportMany(&r, true, dsts, &p, null, fates);
    for (fates) |f| try testing.expectEqual(@as(?bool, true), f);
}

/// Reads the report (inside side-band 1 when `sideband`): true when
/// `dst` was updated, false (`out` says why) when refused.
fn readReport(r: *std.Io.Reader, sideband: bool, dst: []const u8, out: *Push) Error!bool {
    var fate: [1]?bool = .{null};
    try readReportMany(r, sideband, &.{dst}, out, null, &fate);
    return fate[0].?;
}

/// Each of `dsts`' fate in `fates`: true updated, false refused (the
/// first refusal said in `out`); one the report doesn't name fails it.
fn readReportMany(r: *std.Io.Reader, sideband: bool, dsts: []const []const u8, out: *Push, progress: ?@import("protocol.zig").Progress, fates: []?bool) Error!void {
    const a = out.arena.allocator();
    const buf = try a.alloc(u8, pkt.max_len);
    // What hooks and the server said (side-band 2), for a refusal.
    var said: std.ArrayList(u8) = .empty;
    var report: std.ArrayList(u8) = .empty;
    // A MiB, and room for each ref's line: a tag push names thousands.
    var report_max: usize = 1 << 20;
    for (dsts) |d| report_max += d.len + 64;
    if (sideband) {
        while (true) {
            const d = switch (pkt.read(r, buf) catch return out.fail("the remote's answer to the push didn't read", .{})) {
                .flush => break,
                .data => |d| d,
                else => return out.fail("the remote's answer to the push didn't read", .{}),
            };
            if (d.len == 0) continue;
            switch (d[0]) {
                1 => {
                    if (report.items.len + d.len > report_max) return out.fail("the remote's report is too long", .{});
                    try report.appendSlice(a, d[1..]);
                },
                2 => {
                    if (progress) |p| p.say(p.ctx, d[1..]);
                    for (d[1..]) |c| if (said.items.len < max_said) try said.append(a, if (c == '\r') '\n' else c);
                },
                3 => return out.fail("the remote stopped: {f}", .{printable(d[1..])}),
                else => return out.fail("the remote's answer to the push didn't read", .{}),
            }
        }
    }
    var fixed: std.Io.Reader = .fixed(report.items);
    const rr = if (sideband) &fixed else r;
    // `unpack ok`, then a line a ref.
    const unpack = switch (pkt.read(rr, buf) catch return out.fail("the remote didn't report what it did", .{})) {
        .data => |d| pkt.text(d),
        else => return out.fail("the remote didn't report what it did", .{}),
    };
    if (!std.mem.startsWith(u8, unpack, "unpack ")) return out.fail("the remote's report didn't read", .{});
    if (!std.mem.eql(u8, unpack["unpack ".len..], "ok")) return out.fail("the remote couldn't unpack what was sent: {f}", .{printable(unpack["unpack ".len..])});
    var refused_said = false;
    // By name: a tag push names thousands.
    var index: std.StringHashMapUnmanaged(usize) = .empty;
    for (dsts, 0..) |d, i| try index.put(a, d, i);
    while (true) {
        const line = switch (pkt.read(rr, buf) catch return out.fail("the remote's report didn't read", .{})) {
            .flush => break,
            .data => |d| pkt.text(d),
            else => return out.fail("the remote's report didn't read", .{}),
        };
        if (std.mem.startsWith(u8, line, "ok ")) {
            if (index.get(line[3..])) |i| fates[i] = true;
        } else if (std.mem.startsWith(u8, line, "ng ")) {
            const rest = line[3..];
            const sp = std.mem.indexOfScalar(u8, rest, ' ') orelse continue;
            const i = index.get(rest[0..sp]) orelse continue;
            if (!refused_said) refusal(out, dsts[i], rest[sp + 1 ..], said.items);
            refused_said = true;
            fates[i] = false;
        }
    }
    for (dsts, fates) |dst, f| if (f == null) return out.fail("the remote's report doesn't name {s}", .{dst});
}

/// A ref the remote refused, in words with what to do.
fn refusal(out: *Push, dst: []const u8, reason: []const u8, said: []const u8) void {
    const name = shortHead(dst);
    var heard_buf: [400]u8 = undefined;
    const heard = hookWords(&heard_buf, said);
    if (std.mem.indexOf(u8, reason, "non-fast-forward") != null or std.mem.indexOf(u8, reason, "fetch first") != null)
        return out.refuse("{s} on the remote has commits yours doesn't: pull first, then push", .{name});
    if (std.mem.indexOf(u8, reason, "protected") != null)
        return out.refuse("the remote protects {s}: {s}", .{ name, if (heard.len > 0) heard else "push to another branch and open a pull request" });
    if (std.mem.indexOf(u8, reason, "hook") != null)
        return out.refuse("the remote's hook refused {s}: {s}", .{ name, if (heard.len > 0) heard else "it gave no reason" });
    out.refuse("the remote refused {s}: {f}{s}{s}", .{ name, printable(reason), if (heard.len > 0) ": " else "", heard });
}

/// What a hook wrote, its lines joined, printable.
fn hookWords(buf: []u8, said: []const u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var lines = std.mem.tokenizeScalar(u8, said, '\n');
    while (lines.next()) |l| {
        const t = std.mem.trim(u8, l, " \t");
        if (t.len == 0) continue;
        if (w.buffered().len > 0) w.writeByte(' ') catch break;
        for (t) |c| w.writeByte(if (c >= 0x20 and c < 0x7f) c else '?') catch break;
    }
    return w.buffered();
}

const Printable = struct {
    text: []const u8,
    pub fn format(p: Printable, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (p.text[0..@min(p.text.len, 300)]) |c| try w.writeByte(if (c >= 0x20 and c < 0x7f) c else '?');
    }
};

fn printable(text: []const u8) Printable {
    return .{ .text = text };
}

test "the remote-tracking ref moved by a fetch since the push read it is kept, not set back (#469)" {
    var r: Rig = .{ .tmp = undefined };
    try r.init();
    defer r.deinit();
    var repo = (try Repo.discover(testing.allocator, testing.io, r.me, .{})).?;
    defer repo.deinit();
    const t = "refs/remotes/origin/main";
    const lease = (try repo.resolve(t)).?;
    try r.commitIn(r.me, "later");
    const later = (try repo.resolve("refs/heads/main")).?;
    try r.commitIn(r.me, "pushed");
    const pushed = (try repo.resolve("refs/heads/main")).?;
    // Another git fetched `later` meanwhile.
    try git(r.me, &.{ "update-ref", t, &object.hex(later) });
    var p: Push = .{ .arena = .init(testing.allocator) };
    defer p.deinit();
    try after(&repo, .{ .name = "origin", .url = "", .fetch = &.{} }, "main", &p, t, pushed, lease, false);
    try testing.expectEqualSlices(u8, &later, &(try repo.resolve(t)).?);
}

test "a remote-tracking ref a fetch made since Publish read none is kept, the push not failed (#469)" {
    var r: Rig = .{ .tmp = undefined };
    try r.init();
    defer r.deinit();
    var repo = (try Repo.discover(testing.allocator, testing.io, r.me, .{})).?;
    defer repo.deinit();
    const t = "refs/remotes/origin/fresh";
    const theirs = (try repo.resolve("refs/heads/main")).?;
    try r.commitIn(r.me, "pushed");
    const pushed = (try repo.resolve("refs/heads/main")).?;
    try git(r.me, &.{ "update-ref", t, &object.hex(theirs) });
    var p: Push = .{ .arena = .init(testing.allocator) };
    defer p.deinit();
    try after(&repo, .{ .name = "origin", .url = "", .fetch = &.{} }, "main", &p, t, pushed, null, false);
    try testing.expectEqualSlices(u8, &theirs, &(try repo.resolve(t)).?);
}

test "tags (#465): each tag the remote lacks pushed, an annotated one with what it points at; again, up to date; one the remote has elsewhere refused" {
    var r: Rig = .{ .tmp = undefined };
    try r.init();
    defer r.deinit();
    // v1 on a commit the remote has, v2 annotated on one it hasn't.
    try git(r.me, &.{ "tag", "v1" });
    try r.commitIn(r.me, "tagged");
    try git(r.me, &.{ "tag", "-a", "-m", "two", "v2" });
    var p: Push = .{ .arena = .init(testing.allocator) };
    defer p.deinit();
    try r.run(.tags, "", .{}, &p);
    try testing.expectEqual(How.pushed, p.how);
    try testing.expectEqual(@as(u32, 2), p.updated);
    try expectSame(r.me, "refs/tags/v1", r.srv, "refs/tags/v1");
    try expectSame(r.me, "refs/tags/v2", r.srv, "refs/tags/v2");
    try expectSame(r.me, "v2^{commit}", r.srv, "v2^{commit}");
    try git(r.srv, &.{ "fsck", "--strict", "--no-progress" });
    var q: Push = .{ .arena = .init(testing.allocator) };
    defer q.deinit();
    try r.run(.tags, "", .{}, &q);
    try testing.expectEqual(How.up_to_date, q.how);
    // v3 there already at another commit: never moved.
    try git(r.them, &.{ "tag", "v3" });
    try git(r.them, &.{ "push", "-q", "origin", "v3" });
    try git(r.me, &.{ "tag", "v3" });
    try git(r.me, &.{ "tag", "v4" });
    var t: Push = .{ .arena = .init(testing.allocator) };
    defer t.deinit();
    try r.run(.tags, "", .{}, &t);
    try testing.expectEqual(How.pushed, t.how);
    try testing.expectEqual(@as(u32, 1), t.updated);
    try testing.expectEqual(@as(u32, 1), t.rejected);
    try testing.expect(std.mem.indexOf(u8, t.why(), "v3") != null);
    try expectSame(r.them, "refs/tags/v3", r.srv, "refs/tags/v3");
    try expectSame(r.me, "refs/tags/v4", r.srv, "refs/tags/v4");
    try git(r.srv, &.{ "fsck", "--strict", "--no-progress" });
}

test "tags (#478): a tag of a tree is left out and said; the commits' tags beside it still pushed" {
    var r: Rig = .{ .tmp = undefined };
    try r.init();
    defer r.deinit();
    try r.commitIn(r.me, "tagged");
    try git(r.me, &.{ "tag", "v1" });
    try git(r.me, &.{ "tag", "snapshot", "HEAD^{tree}" });
    var p: Push = .{ .arena = .init(testing.allocator) };
    defer p.deinit();
    try r.run(.tags, "", .{}, &p);
    try testing.expectEqual(How.pushed, p.how);
    try testing.expectEqual(@as(u32, 1), p.updated);
    try testing.expectEqual(@as(u32, 1), p.rejected);
    try testing.expect(std.mem.indexOf(u8, p.why(), "snapshot") != null);
    try expectSame(r.me, "refs/tags/v1", r.srv, "refs/tags/v1");
    try git(r.srv, &.{ "fsck", "--strict", "--no-progress" });
    // Alone: refused in words, nothing sent.
    try git(r.me, &.{ "tag", "-d", "v1" });
    var q: Push = .{ .arena = .init(testing.allocator) };
    defer q.deinit();
    try r.run(.tags, "", .{}, &q);
    try testing.expectEqual(How.refused, q.how);
    try testing.expect(std.mem.indexOf(u8, q.why(), "snapshot") != null);
}

test "delete (#465): the remote's branch deleted and our remote-tracking ref with it; moved since we fetched, refused; gone, said" {
    var r: Rig = .{ .tmp = undefined };
    try r.init();
    defer r.deinit();
    try git(r.them, &.{ "checkout", "-q", "-b", "feature" });
    try r.commitIn(r.them, "feature");
    try git(r.them, &.{ "push", "-q", "origin", "feature" });
    try git(r.me, &.{ "fetch", "-q", "origin" });
    // Moved since: refused, kept.
    try r.commitIn(r.them, "more");
    try git(r.them, &.{ "push", "-q", "origin", "feature" });
    var m: Push = .{ .arena = .init(testing.allocator) };
    defer m.deinit();
    try r.run(.delete, "feature", .{}, &m);
    try testing.expectEqual(How.refused, m.how);
    try testing.expect(std.mem.indexOf(u8, m.why(), "fetch") != null);
    try expectSame(r.them, "feature", r.srv, "feature");
    try git(r.me, &.{ "fetch", "-q", "origin" });
    var p: Push = .{ .arena = .init(testing.allocator) };
    defer p.deinit();
    try r.run(.delete, "feature", .{}, &p);
    try testing.expectEqual(How.pushed, p.how);
    const there = try runOut(r.srv, &.{ "for-each-ref", "refs/heads/feature" });
    defer testing.allocator.free(there);
    try testing.expectEqualStrings("", there);
    const here = try runOut(r.me, &.{ "for-each-ref", "refs/remotes/origin/feature" });
    defer testing.allocator.free(here);
    try testing.expectEqualStrings("", here);
    try git(r.srv, &.{ "fsck", "--strict", "--no-progress" });
    var g: Push = .{ .arena = .init(testing.allocator) };
    defer g.deinit();
    try r.run(.delete, "feature", .{}, &g);
    try testing.expectEqual(How.refused, g.how);
    try testing.expect(std.mem.indexOf(u8, g.why(), "no branch feature") != null);
}

test "push.default (#465): simple refuses an upstream of another name; upstream pushes there; current to its namesake; nothing refuses" {
    var r: Rig = .{ .tmp = undefined };
    try r.init();
    defer r.deinit();
    try git(r.me, &.{ "config", "branch.main.merge", "refs/heads/release" });
    try r.commitIn(r.me, "mine");
    try testing.expectEqual(Default.upstream, Default.parse("tracking").?);
    try testing.expectEqual(null, Default.parse("Simple"));
    var s: Push = .{ .arena = .init(testing.allocator) };
    defer s.deinit();
    try r.run(.branch, "main", .{}, &s);
    try testing.expectEqual(How.refused, s.how);
    try testing.expect(std.mem.indexOf(u8, s.why(), "push.default") != null);
    var n: Push = .{ .arena = .init(testing.allocator) };
    defer n.deinit();
    try r.run(.branch, "main", .{ .default = .nothing }, &n);
    try testing.expectEqual(How.refused, n.how);
    var c: Push = .{ .arena = .init(testing.allocator) };
    defer c.deinit();
    try r.run(.branch, "main", .{ .default = .current }, &c);
    try testing.expectEqual(How.pushed, c.how);
    try testing.expectEqualStrings("refs/heads/main", c.dst);
    try expectSame(r.me, "main", r.srv, "main");
    var u: Push = .{ .arena = .init(testing.allocator) };
    defer u.deinit();
    try r.run(.branch, "main", .{ .default = .upstream }, &u);
    try testing.expectEqual(How.pushed, u.how);
    try expectSame(r.me, "main", r.srv, "release");
    try git(r.srv, &.{ "fsck", "--strict", "--no-progress" });
}

test "push options (#465): sent when the remote takes them, its hook sees them; not offered, pushed without" {
    var r: Rig = .{ .tmp = undefined };
    try r.init();
    defer r.deinit();
    try r.tmp.dir.writeFile(testing.io, .{ .sub_path = "srv.git/hooks/pre-receive", .data = "#!/bin/sh\nprintf '%s|%s' \"$GIT_PUSH_OPTION_COUNT\" \"$GIT_PUSH_OPTION_1\" > \"$GIT_DIR/heard\"\n", .flags = .{ .permissions = .executable_file } });
    try r.commitIn(r.me, "mine");
    var p: Push = .{ .arena = .init(testing.allocator) };
    defer p.deinit();
    try r.run(.branch, "main", .{ .push_options = &.{ "ci.skip", "merge_request.create" } }, &p);
    try testing.expectEqual(How.pushed, p.how);
    // Not offered: no options went, so the hook heard none.
    const none = try r.tmp.dir.readFileAlloc(testing.io, "srv.git/heard", testing.allocator, .limited(256));
    defer testing.allocator.free(none);
    try testing.expectEqualStrings("0|", none);
    try git(r.srv, &.{ "config", "receive.advertisePushOptions", "true" });
    try r.commitIn(r.me, "more");
    var q: Push = .{ .arena = .init(testing.allocator) };
    defer q.deinit();
    try r.run(.branch, "main", .{ .push_options = &.{ "ci.skip", "merge_request.create" } }, &q);
    try testing.expectEqual(How.pushed, q.how);
    const heard = try r.tmp.dir.readFileAlloc(testing.io, "srv.git/heard", testing.allocator, .limited(256));
    defer testing.allocator.free(heard);
    try testing.expectEqualStrings("2|merge_request.create", heard);
    // One with a newline isn't sent at all.
    try r.commitIn(r.me, "third");
    var b: Push = .{ .arena = .init(testing.allocator) };
    defer b.deinit();
    try testing.expectError(error.Failed, r.run(.branch, "main", .{ .push_options = &.{"a\nb"} }, &b));
}

test "sourceOf (#465): a remote-tracking ref's remote and branch through the refspecs; another remote's mapping, or two, said" {
    const a = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const std_spec = fetch.Refspec.parse("+refs/heads/*:refs/remotes/origin/*").?;
    const odd = fetch.Refspec.parse("+refs/heads/*:refs/remotes/up/*").?;
    // "origin/feature" maps from the remote named up, not origin.
    const two = [_]fetch.Remote{
        .{ .name = "origin", .url = "x", .fetch = &.{odd} },
        .{ .name = "up", .url = "y", .fetch = &.{std_spec} },
    };
    const got = try sourceOf(arena.allocator(), &two, "refs/remotes/origin/feature");
    try testing.expectEqualStrings("up", got.found.remote.name);
    try testing.expectEqualStrings("feature", got.found.branch);
    const both = [_]fetch.Remote{
        .{ .name = "origin", .url = "x", .fetch = &.{std_spec} },
        .{ .name = "mirror", .url = "y", .fetch = &.{std_spec} },
    };
    try testing.expect(try sourceOf(arena.allocator(), &both, "refs/remotes/origin/feature") == .ambiguous);
    try testing.expect(try sourceOf(arena.allocator(), &both, "refs/remotes/else/feature") == .none);
}

test "delete (#465): what was confirmed is what's deleted: the remote moved since, even fetched since, refused" {
    var r: Rig = .{ .tmp = undefined };
    try r.init();
    defer r.deinit();
    try git(r.them, &.{ "checkout", "-q", "-b", "feature" });
    try r.commitIn(r.them, "feature");
    try git(r.them, &.{ "push", "-q", "origin", "feature" });
    try git(r.me, &.{ "fetch", "-q", "origin" });
    var repo = (try Repo.discover(testing.allocator, testing.io, r.me, .{})).?;
    const confirmed = (try repo.resolve("refs/remotes/origin/feature")).?;
    repo.deinit();
    // Asked about at `confirmed`; meanwhile it moved and a fetch saw it.
    try r.commitIn(r.them, "more");
    try git(r.them, &.{ "push", "-q", "origin", "feature" });
    try git(r.me, &.{ "fetch", "-q", "origin" });
    var p: Push = .{ .arena = .init(testing.allocator) };
    defer p.deinit();
    r.confirmed = confirmed;
    try r.run(.delete, "feature", .{}, &p);
    try testing.expectEqual(How.refused, p.how);
    try expectSame(r.them, "feature", r.srv, "feature");
}
