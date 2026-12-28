// SPDX-License-Identifier: MIT

//! What's New in swala (#586): the release notes `release_notes.zig`
//! picks, as a page tab in the About tab's place (Help › What's New,
//! `show_release_notes`, and once after an update): the sections'
//! Markdown through `markdown_blocks.zig` (links opened by the desktop),
//! scrolled, a `document` node named for the page.
// ponytail: one page tab for About and What's New (`View.about_page`):
// opening one shows it in the other's place; two tabs when asked for.

const std = @import("std");
const zui = @import("zui");
const md = @import("../markdown.zig");
const markdown_blocks = @import("../markdown_blocks.zig");
const release_notes = @import("../release_notes.zig");
const build_options = @import("build_options");

/// The notes shown, in their own arena.
pub const Notes = struct {
    arena: std.heap.ArenaAllocator,
    title: []const u8,
    /// The page as Markdown, and its blocks.
    text: []const u8,
    blocks: []const md.Block,

    pub fn deinit(n: *Notes) void {
        n.arena.deinit();
        n.* = undefined;
    }
};

/// The notes of this build after `since` (an update's), else every
/// section up to this version (none newer when it's a dev build: all).
pub fn make(gpa: std.mem.Allocator, since: ?release_notes.Version, every: bool) error{OutOfMemory}!Notes {
    return makeFrom(gpa, release_notes.changelog, build_options.version, since, every);
}

/// `make` from `changelog` for version `version` (tests).
pub fn makeFrom(gpa: std.mem.Allocator, changelog: []const u8, version: []const u8, since: ?release_notes.Version, every: bool) error{OutOfMemory}!Notes {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const all = try release_notes.sections(a, changelog);
    const current = release_notes.Version.parse(version) orelse release_notes.Version{ .major = 0, .minor = 0, .patch = 0 };
    // A dev build, or one past the changelog: up to its newest.
    const upto = if (release_notes.has(all, current) or all.len == 0) current else all[0].version;
    const lowest: release_notes.Version = .{ .major = 0, .minor = 0, .patch = 0 };
    const picked = try release_notes.pick(a, all, if (every) lowest else since, upto);
    // Version 0.0.0 itself is never released: `lowest` excludes nothing.
    const text = if (picked.len > 0) try release_notes.markdown(a, picked) else "No release notes in this build.";
    const title = if (picked.len > 0) try std.fmt.allocPrint(a, "What's New in swala {s}", .{picked[0].name}) else "What's New in swala";
    const blocks = try md.parse(a, text);
    return .{ .arena = arena, .title = title, .text = text, .blocks = blocks };
}

/// The page in `rect`.
pub fn build(f: *zui.Ui.Frame, rect: zui.DrawList.Rect, notes: *const Notes, code_faces: []const zui.text.Face) !void {
    try f.draw(.{ .rect = .{ .bounds = rect, .color = f.theme.colors.background } });
    const s = f.scale;
    const margin = @round(32 * s);
    const width = @min(rect.w - 2 * margin, @round(760 * s));
    if (width <= 0) return;
    const opts: markdown_blocks.Options = .{ .code_faces = if (code_faces.len > 0) code_faces else null };
    const h = try markdown_blocks.height(f, notes.blocks, width, opts);
    const sid = f.id(@src(), 0);
    const sc = try f.state(zui.Scroll, sid);
    const bounds: zui.Scroll.Bounds = .{ .hit = rect, .view = rect, .content_w = rect.w, .content_h = h + 2 * margin, .step = @round(48 * s), .bar = @round(8 * s) };
    try sc.update(f, sid, bounds);
    try f.draw(.{ .push_clip = rect });
    try sc.begin(f, rect);
    const x = rect.x + @max(margin, (rect.w - width) / 2);
    const y = rect.y + margin - @as(f32, @floatCast(sc.y));
    try f.beginNode(.{ .role = .document, .label = notes.title, .bounds = rect });
    _ = try markdown_blocks.draw(f, notes.blocks, x, y, width, opts);
    f.endNode();
    try sc.end(f);
    try f.draw(.pop_clip);
    try sc.bars(f, sid, bounds, f.theme.scrollbar());
}

const testing = std.testing;

test "release notes page (#586): an update's notes from the version after the last run; every section when asked" {
    var since = try make(testing.allocator, release_notes.Version.parse("0.8.0"), false);
    defer since.deinit();
    var all = try make(testing.allocator, null, true);
    defer all.deinit();
    try testing.expect(std.mem.startsWith(u8, since.title, "What's New in swala "));
    try testing.expect(std.mem.indexOf(u8, since.text, "## swala 0.9.0") != null);
    try testing.expect(std.mem.indexOf(u8, since.text, "## swala 0.8.0") == null);
    try testing.expect(std.mem.indexOf(u8, all.text, "## swala 0.1.0") != null or std.mem.indexOf(u8, all.text, "## swala 0.2.0") != null);
}
