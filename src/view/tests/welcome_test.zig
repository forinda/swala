// SPDX-License-Identifier: MIT

//! The Welcome tab (#122): the ways in and the recent folders and
//! files, each a link; no project until one is opened.

const std = @import("std");
const zui = @import("zui");
const harness = @import("../test_harness.zig");
const Harness = harness.Harness;
const ProjectFixture = harness.ProjectFixture;
const nodeOf = harness.nodeOf;
const Recent = @import("../../recent.zig").Recent;

/// The Welcome tab shown in a window with room for it, files open in
/// tabs, the recent list kept in the fixture's folder.
fn welcome(h: *Harness, p: *ProjectFixture) !void {
    try p.init(h);
    try p.withFiles(h);
    h.view.open_file = null;
    h.view.recent_store = .{ .io = std.testing.io, .dir = p.tmp.dir };
    _ = try h.view.files.?.untitled();
    try h.view.showWelcome();
    try h.w.resize(600, 500, 1);
    try h.frame();
}

fn done(h: *Harness, p: *ProjectFixture) void {
    h.view.show(&h.editor, null, null) catch {};
    p.deinit();
}

test "welcome: the first tab, the ways in as links, sections named for screen readers" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try welcome(&h, &p);
    defer done(&h, &p);
    try std.testing.expect(nodeOf(&h.ui, .group, "Start") != null);
    for ([_][]const u8{ "New File", "Open File…", "Open Folder…", "Go to File", "Command Palette" }) |l|
        try std.testing.expect(nodeOf(&h.ui, .link, l) != null);
    const tab = nodeOf(&h.ui, .tab, "Welcome") orelse return error.TestNoWelcomeTab;
    try std.testing.expect(tab.state.selected);
}

test "welcome: New File opens an untitled tab in its place" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try welcome(&h, &p);
    defer done(&h, &p);
    const before = h.view.files.?.list.items.len;
    h.clickNode(.link, "New File");
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.welcome_shown);
    try std.testing.expectEqual(before + 1, h.view.files.?.list.items.len);
    try std.testing.expect(h.view.document.?.isUntitled());
}

test "welcome: typing on the page edits nothing" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try welcome(&h, &p);
    defer done(&h, &p);
    h.w.inject(.{ .text = .init("x") });
    h.key(.a, .{ .ctrl = true });
    try h.frame();
    try std.testing.expect(h.view.welcome_shown);
    try harness.expectContents(&h, "");
}

test "welcome: a file opened is listed, kept and read back; one gone is dropped" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try welcome(&h, &p);
    defer done(&h, &p);
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "{s}/a.txt", .{h.view.project.root});
    // No folder open: the file is what was opened (#265).
    const root = h.view.project.root;
    h.view.project.root = "";
    defer h.view.project.root = root;
    try std.testing.expect(try h.view.openFile(path));
    try std.testing.expectEqual(1, h.view.recent.len);
    try std.testing.expectEqualStrings("a.txt", std.fs.path.basename(h.view.recent.items()[0].path()));
    // Read back from the state folder.
    var again = Recent.load(std.testing.io, p.tmp.dir);
    try std.testing.expectEqual(1, again.len);
    try h.view.showWelcome();
    try h.frame();
    try std.testing.expect(nodeOf(&h.ui, .group, "Recent Files") != null);
    try std.testing.expect(nodeOf(&h.ui, .link, "a.txt") != null);
    // Gone: left out when read, taken off when followed.
    try p.tmp.dir.deleteFile(std.testing.io, "a.txt");
    again = Recent.load(std.testing.io, p.tmp.dir);
    try std.testing.expectEqual(0, again.len);
    h.clickNode(.link, "a.txt");
    try h.frame();
    try std.testing.expectEqual(0, h.view.recent.len);
}

test "welcome: a recent folder opens as the project" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try welcome(&h, &p);
    defer done(&h, &p);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.cwd().realPathFile(std.testing.io, h.view.project.root, &buf);
    const src = try std.fmt.allocPrint(std.testing.allocator, "{s}/src", .{buf[0..n]});
    defer std.testing.allocator.free(src);
    h.view.recent.add(.folder, src);
    try h.frame();
    h.clickNode(.link, "src");
    try h.frame();
    try std.testing.expectEqualStrings(src, h.view.project.root);
}

test "welcome: closing its tab shows the file behind it; Help › Welcome brings it back" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try welcome(&h, &p);
    defer done(&h, &p);
    const tab = nodeOf(&h.ui, .button, "Close Welcome") orelse return error.TestNoClose;
    h.click(.{ .x = tab.bounds.x + tab.bounds.w / 2, .y = tab.bounds.y + tab.bounds.h / 2 });
    try h.frame();
    try h.frame();
    try std.testing.expect(!h.view.welcome);
    try std.testing.expect(nodeOf(&h.ui, .tab, "Welcome") == null);
    try harness.runJsonForTest(&h.view, "{\"show_welcome\": {}}");
    try h.frame();
    try std.testing.expect(h.view.welcome_shown);
}

test "welcome: with no folder open, Go to File says how to open one" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    h.view.project.root = "";
    try h.view.quickOpen();
    try h.frame();
    // #347: the box opens (: still goes to a line), its one row saying so.
    try std.testing.expect(h.view.palette_open);
    try std.testing.expect(harness.nodeOf(&h.ui, .label, "Open a folder to search its files") != null);
}

test "welcome: an untouched untitled file behind it isn't a tab; closing the last tab brings it back" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try welcome(&h, &p);
    defer done(&h, &p);
    try std.testing.expect(nodeOf(&h.ui, .tab, "Untitled") == null);
    // A file opened, then closed: the Welcome tab again, no Untitled.
    var buf: [256]u8 = undefined;
    try std.testing.expect(try h.view.openFile(try std.fmt.bufPrint(&buf, "{s}/a.txt", .{h.view.project.root})));
    try h.view.closeTabNow(h.view.files.?.list.items[0]);
    try h.view.closeTabNow(h.view.files.?.list.items[0]);
    try h.frame();
    try std.testing.expect(h.view.welcome_shown);
    try std.testing.expect(nodeOf(&h.ui, .tab, "Untitled") == null);
    try std.testing.expect(nodeOf(&h.ui, .tab, "Welcome") != null);
}

test "welcome: the repository is a link under the version" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try welcome(&h, &p);
    defer done(&h, &p);
    try std.testing.expect(nodeOf(&h.ui, .link, "github.com/forinda/swala") != null);
}

test "welcome (#265): files opened inside the open folder aren't listed; the folder is" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try welcome(&h, &p);
    defer done(&h, &p);
    h.view.noteRecent(.folder, h.view.project.root); // as opening it does
    var buf: [256]u8 = undefined;
    // The fixture's root is relative (.zig-cache/tmp/...): compared on real paths.
    try std.testing.expect(try h.view.openFile(try std.fmt.bufPrint(&buf, "{s}/a.txt", .{h.view.project.root})));
    try std.testing.expect(try h.view.openFile(try std.fmt.bufPrint(&buf, "{s}/src/b.zig", .{h.view.project.root})));
    try std.testing.expectEqual(1, h.view.recent.len);
    try std.testing.expectEqual(.folder, h.view.recent.items()[0].kind);
    try std.testing.expectEqual(1, Recent.load(std.testing.io, p.tmp.dir).len);
}

test "welcome (#265): a file outside the open folder is listed, a sibling sharing its name's start too" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try welcome(&h, &p);
    defer done(&h, &p);
    // The open folder is `<tmp>/src`; `<tmp>/a.txt` is outside it, and so
    // is `<tmp>/src2/c.txt`, whose path starts with the folder's.
    try p.tmp.dir.createDirPath(std.testing.io, "src2");
    try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src2/c.txt", .data = "c\n" });
    var root_buf: [256]u8 = undefined;
    const tmp_root = h.view.project.root;
    h.view.project.root = try std.fmt.bufPrint(&root_buf, "{s}/src", .{tmp_root});
    defer h.view.project.root = tmp_root;
    var buf: [256]u8 = undefined;
    try std.testing.expect(try h.view.openFile(try std.fmt.bufPrint(&buf, "{s}/a.txt", .{tmp_root})));
    try std.testing.expect(try h.view.openFile(try std.fmt.bufPrint(&buf, "{s}/src2/c.txt", .{tmp_root})));
    try std.testing.expect(try h.view.openFile(try std.fmt.bufPrint(&buf, "{s}/src/b.zig", .{tmp_root})));
    try std.testing.expectEqual(2, h.view.recent.len);
    try std.testing.expectEqualStrings("c.txt", std.fs.path.basename(h.view.recent.items()[0].path()));
    try std.testing.expectEqualStrings("a.txt", std.fs.path.basename(h.view.recent.items()[1].path()));
}

test "welcome (#265): a root through a symbolic link: files opened by either path aren't listed" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // the fixture's link needs a privilege there
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try welcome(&h, &p);
    defer done(&h, &p);
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real = real_buf[0..try std.Io.Dir.cwd().realPathFile(std.testing.io, h.view.project.root, &real_buf)];
    try p.tmp.dir.symLink(std.testing.io, real, "link", .{ .is_directory = true });
    var link_buf: [256]u8 = undefined;
    const tmp_root = h.view.project.root;
    h.view.project.root = try std.fmt.bufPrint(&link_buf, "{s}/link", .{tmp_root});
    defer h.view.project.root = tmp_root;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expect(try h.view.openFile(try std.fmt.bufPrint(&buf, "{s}/link/a.txt", .{tmp_root})));
    try std.testing.expect(try h.view.openFile(try std.fmt.bufPrint(&buf, "{s}/src/b.zig", .{real})));
    try std.testing.expectEqual(0, h.view.recent.len);
}

/// Whether a background fill starting above `r` runs on into it: a page
/// drawn over the panes below it.
fn coveredFrom(h: *Harness, r: zui.DrawList.Rect) !bool {
    var f = try h.ui.begin(600, 500, 1);
    try h.view.build(&f);
    try f.end();
    var buf: [64]zui.DrawList.Rect = undefined;
    for (harness.rectsOf(&f, f.theme.colors.background, &buf)) |b|
        if (b.y < r.y and b.y + b.h > r.y + 1 and b.x < r.x + r.w and b.x + b.w > r.x) return true;
    return false;
}

test "welcome: Ctrl+J opens Problems below the page, not under it" {
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try welcome(&h, &p);
    defer done(&h, &p);
    h.key(.j, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.welcome_shown);
    try std.testing.expect(h.view.problems.open);
    const problems = nodeOf(&h.ui, .tab_panel, "Problems") orelse return error.TestNoProblems;
    try std.testing.expect(problems.bounds.h > 0);
    try std.testing.expect(!try coveredFrom(&h, problems.bounds));
    // Settings, drawn by the app, is given the room above it too.
    h.view.showSettings();
    try h.frame();
    const area = h.view.settings_area orelse return error.TestNoSettingsArea;
    try std.testing.expect(area.y + area.h <= problems.bounds.y);
}

test "welcome: the terminal opens and is drawn below the page" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var h: Harness = undefined;
    try h.init("");
    defer h.deinit();
    var p: ProjectFixture = undefined;
    try welcome(&h, &p);
    defer done(&h, &p);
    h.view.terminals.gpa = std.testing.allocator;
    h.view.terminals.io = std.testing.io;
    h.key(.grave, .{ .ctrl = true });
    try h.frame();
    try h.frame();
    try std.testing.expect(h.view.welcome_shown);
    try std.testing.expect(h.view.terminals.shown);
    const term = for (h.ui.semantics) |n| {
        if (n.role == .document and std.mem.startsWith(u8, n.label, "Terminal ")) break n;
    } else return error.TestNoTerminal;
    try std.testing.expect(!try coveredFrom(&h, term.bounds));
}
