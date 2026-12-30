// SPDX-License-Identifier: MIT

//! The image viewer (#499): an image file shown as its picture in its
//! text's place, as VS Code's and JetBrains' image viewers and GNOME's
//! Loupe show one. Every format zui's `media.load` reads but PDF: PNG,
//! JPEG, GIF and WebP (animations play; their first frame under reduced
//! motion), BMP, ICO, JPEG 2000 and SVG, told by their signature
//! (`media.sniff`), not only their name, and only while the file is as
//! saved (an `.svg` being typed into stays text). Decoded on a thread of
//! its own (`Job`) from a snapshot of the file's text, within zui's
//! budget (256 MiB in; 64 megapixels a picture, twice that for an
//! animation's frames), and again when the file changes on disk; a tab
//! closed mid-decode lets the thread finish alone. One that can't be
//! read is said and shown as the file would be without the viewer: an
//! SVG's text, another's binary page. Drawn by zui's `imageView`: fitted
//! to the tab, zoomed with the wheel or + and - (0 fits, 1 is 100%),
//! panned by dragging or the arrows. An `image` node "Image: logo.png,
//! 512 by 512 pixels". An SVG opens as its text and back
//! (`image_toggle_text`).
//!
//! Spec: https://developer.gnome.org/hig/patterns/containers/image-views.html
// ponytail: no checkerboard under transparency, and Ctrl+Plus/Minus/0
// zoom the font, not the image: zui's `imageView` doesn't say where it
// drew nor take a zoom from outside yet (forinda/z-ui#1013); then both.
// ponytail: each tab shown decodes at once on its own thread, copies the
// file (up to 256 MiB) first and keeps its pixels while open (a JPEG
// 2000's working memory is larger still): one decode at a time, from the
// mapping, and the pixels of tabs not shown dropped past a total, when
// that matters.

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const Document = @import("../Document.zig");
const Rope = @import("../rope.zig").Rope;
const tabs = @import("tabs.zig");

/// What `media.load` is given: zui's budget.
pub const options: zui.media.LoadOptions = .{};

/// The image format `d` holds, by its first bytes: null for a text file,
/// a PDF, bytes no decoder knows, or a file changed since it was saved.
/// Most raster signatures count in a binary file or one named as an
/// image; BMP's and ICO's, two loose bytes, only in one so named (a text
/// file starting "BM" isn't a bitmap); an SVG only in a `.svg`.
pub fn kindOf(d: *const Document) ?zui.media.Kind {
    if (@constCast(d).modified()) return null;
    var head: [4096]u8 = undefined;
    const got = d.editor.buffer.text.copy(0, &head);
    const kind = zui.media.sniff(got) orelse return null;
    const ext = std.fs.path.extension(d.path);
    return switch (kind) {
        // Documents, sounds (zui v0.19) and videos (v0.20) aren't pictures.
        .pdf, .xps, .wav, .test_video, .webm, .matroska, .mp4, .quicktime => null,
        .svg => if (std.ascii.eqlIgnoreCase(ext, ".svg")) kind else null,
        .bmp, .ico => if (named(ext)) kind else null,
        else => if (d.binary() or named(ext)) kind else null,
    };
}

/// The names image files go by: what `media.load` reads.
const extensions = [_][]const u8{ ".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp", ".ico", ".cur", ".jp2", ".j2k", ".j2c", ".jpx", ".jpf" };

fn named(ext: []const u8) bool {
    for (extensions) |e| if (std.ascii.eqlIgnoreCase(e, ext)) return true;
    return false;
}

/// A decode on its thread: the text's snapshot in, the media out. Its
/// page takes the result once `done`; a page gone first `abandoned` it,
/// and the thread frees all of it.
const Job = struct {
    gpa: std.mem.Allocator,
    text: Rope,
    wake: ?Rope.Done,
    thread: std.Thread = undefined,
    state: std.atomic.Value(State) = .init(.running),
    result: zui.media.LoadError!zui.media.Media = error.Unsupported,

    const State = enum(u8) { running, done, abandoned };

    fn run(j: *Job) void {
        j.result = decode(j.gpa, &j.text);
        j.text.deinit();
        if (j.state.cmpxchgStrong(.running, .done, .acq_rel, .acquire) == null) {
            if (j.wake) |w| w.call(w.ctx);
            return;
        }
        // Nobody waits for it any more.
        if (j.result) |*m| m.deinit(j.gpa) else |_| {}
        j.gpa.destroy(j);
    }
};

fn decode(gpa: std.mem.Allocator, text: *const Rope) zui.media.LoadError!zui.media.Media {
    if (text.len() > options.max_bytes) return error.TooLarge;
    const bytes = try gpa.alloc(u8, text.len());
    defer gpa.free(bytes);
    _ = text.copy(0, bytes);
    return zui.media.load(gpa, bytes, options);
}

/// A tab's image: its decode, the media, why it isn't shown.
pub const Page = struct {
    gpa: std.mem.Allocator,
    job: ?*Job = null,
    media: ?zui.media.Media = null,
    /// The media replaced, kept until a later frame (`retired_at`): a
    /// group drawn earlier in this frame may still point at its pixels.
    retired: ?zui.media.Media = null,
    retired_at: u64 = 0,
    /// Why the image can't be shown ("" while it decodes or shows); set,
    /// the file shows as it would without the viewer.
    why: []const u8 = "",
    /// `why` said in a notice.
    said: bool = false,
    /// The text's `Buffer.changes` decoded (null: not yet).
    read_at: ?u64 = null,
    /// An SVG shown as its text.
    as_text: bool = false,
    /// The view's zoom last frame (the status bar's).
    zoom: f32 = 1,
    fitted: bool = true,

    /// A decode still running is left to finish alone.
    pub fn deinit(p: *Page) void {
        p.drop();
        if (p.media) |*m| m.deinit(p.gpa);
        if (p.retired) |*m| m.deinit(p.gpa);
        p.* = undefined;
    }

    /// The decode let go: left to its thread if running, else freed.
    fn drop(p: *Page) void {
        const j = p.job orelse return;
        p.job = null;
        // The handle copied first: once abandoned, the thread may free `j`.
        const t = j.thread;
        if (j.state.cmpxchgStrong(.running, .abandoned, .acq_rel, .acquire) == null) return t.detach();
        j.thread.join();
        if (j.result) |*m| m.deinit(p.gpa) else |_| {}
        p.gpa.destroy(j);
    }

    /// Takes a finished decode, or waits for one when `block`.
    fn finish(p: *Page, block: bool, serial: u64) void {
        const j = p.job orelse return;
        if (!block and j.state.load(.acquire) != .done) return;
        j.thread.join();
        p.job = null;
        defer p.gpa.destroy(j);
        if (p.media) |m| {
            if (p.retired) |*r| r.deinit(p.gpa); // from an earlier frame: drawn and gone
            p.retired = m;
            p.retired_at = serial;
        }
        p.media = null;
        p.said = false;
        p.media = j.result catch |e| {
            p.why = switch (e) {
                error.TooLarge => "It's too large: more than 256 MiB, or more than 64 million pixels.",
                error.Malformed => "It's damaged: it can't be read as the format it says it is.",
                error.Unsupported => "Its format isn't one swala reads.",
                error.OutOfMemory => "There wasn't the memory to read it.",
            };
            return;
        };
        p.why = "";
    }

    /// A decode of `d` started when its text changed since the last (an
    /// older one still running let go).
    fn start(p: *Page, d: *const Document, wake: ?Rope.Done) void {
        const at = d.editor.buffer.changes;
        if (p.read_at == at) return;
        p.drop();
        p.read_at = at;
        p.why = "";
        const j = p.gpa.create(Job) catch {
            p.why = "There wasn't the memory to read it.";
            return;
        };
        j.* = .{ .gpa = p.gpa, .text = d.editor.buffer.text.clone(), .wake = wake };
        j.thread = std.Thread.spawn(.{}, Job.run, .{j}) catch {
            j.text.deinit();
            p.gpa.destroy(j);
            p.why = "It couldn't be read: no thread to decode it on.";
            return;
        };
        p.job = j;
    }
};

/// The page of the file shown in `v`'s group, made on first use; null
/// when it isn't an image.
pub fn pageOf(v: *View) ?*Page {
    const d = v.document orelse return null;
    if (kindOf(d) == null) return null;
    const i = tabs.shownIndex(v) orelse return null;
    const o = v.tabs.items[i];
    if (o.image) |p| return p;
    const p = v.editor.gpa.create(Page) catch return null;
    p.* = .{ .gpa = v.editor.gpa };
    o.image = p;
    return p;
}

/// Whether the image shows in the text's place: an image file shown,
/// not as its text.
pub fn shown(v: *const View) bool {
    if (v.pageShown()) return false;
    const d = v.document orelse return false;
    if (kindOf(d) == null) return false;
    const i = tabs.shownIndex(v) orelse return false;
    const p = v.tabs.items[i].image orelse return true;
    return !p.as_text and (p.why.len == 0 or p.read_at != d.editor.buffer.changes);
}

/// The page over `rect`; `text_id` the hidden text's, whose keys the
/// view takes while shown.
pub fn build(v: *View, f: *zui.Ui.Frame, rect: zui.DrawList.Rect, text_id: ?zui.Id) !void {
    const p = pageOf(v) orelse return;
    const d = v.document.?;
    // Pixels retired in an earlier frame: that frame's drawing is done.
    if (p.retired != null and p.retired_at != f.serial) {
        p.retired.?.deinit(p.gpa);
        p.retired = null;
    }
    p.finish(false, f.serial);
    p.start(d, if (v.files) |fs| fs.wake else null);
    const c = f.theme.colors;
    const s = f.scale;
    try f.draw(.{ .rect = .{ .bounds = rect, .color = c.background } });
    const name = try std.fmt.allocPrint(f.arena, "{f}", .{std.unicode.fmtUtf8(std.fs.path.basename(d.path))});
    if (p.why.len > 0) {
        // Shown as it would be without the viewer from the next frame.
        if (!p.said) v.say(.warning, "{s} can't be shown as an image. {s}", .{ name, p.why });
        p.said = true;
        f.redrawIn(0);
        return;
    }
    const m = if (p.media) |*m| m else {
        const words = try std.fmt.allocPrint(f.arena, "Loading {s}…", .{name});
        const ch = zui.widgets.controlHeight(f);
        const at: zui.DrawList.Rect = .{ .x = rect.x + 16 * s, .y = rect.y + @max(0, rect.h / 3), .w = @max(0, rect.w - 32 * s), .h = ch };
        try f.beginNode(.{ .role = .status, .label = words, .bounds = at });
        defer f.endNode();
        try zui.widgets.label(f, at, words, .{ .color = c.text_muted });
        return;
    };
    // An SVG's toolbar above the picture: Open as Text.
    var area = rect;
    if (m.kind == .svg) {
        const pad = @round(8 * s);
        const ch = zui.widgets.controlHeight(f);
        const bar_h = ch + 2 * pad;
        if (rect.h > 2 * bar_h) {
            area.y += bar_h;
            area.h -= bar_h;
            try @import("../divider.zig").horizontal(f, rect.x, area.y, rect.w);
            const bw = @ceil(zui.text.width(f.faces, "Open as Text", f.theme.text_sizes.body * s)) + 2 * @round(f.theme.spacing.lg * s);
            if (try zui.widgets.button(f, @src(), .{ .x = rect.x + pad, .y = rect.y + pad, .w = @min(bw, @max(0, rect.w - 2 * pad)), .h = ch }, "Open as Text", .{})) {
                toggleText(v) catch {};
                f.redrawIn(0);
            }
        }
    }
    const sz = m.size();
    const label = try std.fmt.allocPrint(f.arena, "Image: {s}, {d} by {d} pixels", .{ name, whole(sz.w), whole(sz.h) });
    const what: zui.widgets.ImageSource = switch (m.value) {
        .image => |i| .{ .still = .{ .pixels = i.pixels, .width = i.width, .height = i.height } },
        .animation => |*a| if (f.reduceMotion() and a.frames.len > 0)
            .{ .still = .{ .pixels = a.frames[0].pixels, .width = a.width, .height = a.height } }
        else
            .{ .animated = a },
        .vector => |*doc| .{ .vector = .{ .doc = doc, .w = sz.w, .h = sz.h } },
        .document, .sound, .video => return,
    };
    const here = @src();
    const view_id = f.id(here, 0);
    const res = try zui.widgets.imageView(f, here, area, what, .{ .label = label });
    p.zoom = res.zoom;
    p.fitted = res.fitted;
    // Its keys said: the node is the last image one.
    var k = f.semantics.nodes.items.len;
    while (k > 0) {
        k -= 1;
        const n = &f.semantics.nodes.items[k];
        if (n.role == .image) {
            n.description = "Plus and minus zoom, 0 fits, 1 shows 100%, the arrows pan";
            break;
        }
    }
    // The view takes the keys meant for the hidden text (in the active
    // group): asked for it, held by it, or held by nothing; never from
    // the explorer or the tabs.
    if (text_id) |tid| {
        const now = f.input.?.focused;
        if (now == tid or now == .none or v.focus_text or v.focus_text_now) f.focus(view_id);
    }
}

/// A size from a decoder (an SVG's may be anything a float holds) as a
/// whole number, saturated: never a panic on NaN or a huge value.
fn whole(x: f32) u64 {
    return std.math.lossyCast(u64, @round(x));
}

/// "247 bytes", "1.5 KiB", "3.2 MiB": a size as people read it.
fn sizeText(a: std.mem.Allocator, n: usize) ![]const u8 {
    if (n < 1024) return std.fmt.allocPrint(a, "{d} bytes", .{n});
    const f: f64 = @floatFromInt(n);
    if (n < 1 << 20) return std.fmt.allocPrint(a, "{d:.1} KiB", .{f / 1024});
    return std.fmt.allocPrint(a, "{d:.1} MiB", .{f / (1 << 20)});
}

/// The status bar's items for the image shown: its size in pixels and
/// bytes, the zoom and its format; null when no image shows.
pub fn statusItems(v: *View, a: std.mem.Allocator) !?[]const []const u8 {
    if (!shown(v)) return null;
    const p = pageOf(v) orelse return null;
    const bytes = try sizeText(a, v.document.?.editor.buffer.text.len());
    const m = if (p.media) |*m| m else return try a.dupe([]const u8, &.{bytes});
    const sz = m.size();
    const dims = try std.fmt.allocPrint(a, "{d} × {d} pixels", .{ whole(sz.w), whole(sz.h) });
    const zoom = try std.fmt.allocPrint(a, "{s}{d}%", .{ if (p.fitted) "Fit " else "", whole(p.zoom * 100) });
    return try a.dupe([]const u8, &.{ dims, bytes, zoom, m.kind.name() });
}

/// An SVG shown as its text, or as its picture again.
pub fn toggleText(v: *View) error{ OutOfMemory, NotAnImage }!void {
    const d = v.document orelse return error.NotAnImage;
    if (kindOf(d) != .svg) return error.NotAnImage;
    const p = pageOf(v) orelse return error.OutOfMemory;
    p.as_text = !p.as_text;
    if (p.as_text) v.focus_text = true;
}

/// `image_info`'s answer: the image shown, as JSON.
pub fn info(v: *View, a: std.mem.Allocator) error{ OutOfMemory, NotAnImage }![]const u8 {
    const d = v.document orelse return error.NotAnImage;
    const kind = kindOf(d) orelse return error.NotAnImage;
    const p = pageOf(v) orelse return error.OutOfMemory;
    p.finish(false, std.math.maxInt(u64)); // between frames
    var out: std.Io.Writer.Allocating = .init(a);
    var s: std.json.Stringify = .{ .writer = &out.writer };
    const sz: zui.media.Media.Size = if (p.media) |*m| m.size() else .{ .w = 0, .h = 0 };
    s.write(.{
        .kind = kind.name(),
        .width = whole(sz.w),
        .height = whole(sz.h),
        .bytes = d.editor.buffer.text.len(),
        .zoom = p.zoom,
        .fitted = p.fitted,
        .decoding = p.job != null,
        .as_text = p.as_text,
        .why = p.why,
    }) catch return error.OutOfMemory;
    return out.written();
}

/// Waits for the shown image's decode (tests).
pub fn wait(v: *View) void {
    const p = pageOf(v) orelse return;
    p.finish(true, std.math.maxInt(u64));
}

test "kindOf: by signature, a raster one in a binary file or one named as an image, an SVG only in a .svg, never a PDF" {
    const gpa = std.testing.allocator;
    const Case = struct { path: []const u8, text: []const u8, want: ?zui.media.Kind };
    const png_head = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR";
    for ([_]Case{
        .{ .path = "a.txt", .text = png_head, .want = .png },
        .{ .path = "a.png", .text = "not a png\n", .want = null },
        .{ .path = "notes.txt", .text = "BMW notes\n", .want = null },
        .{ .path = "a.bmp", .text = "BM....", .want = .bmp },
        .{ .path = "a.svg", .text = "<svg xmlns=\"http://www.w3.org/2000/svg\"/>", .want = .svg },
        .{ .path = "a.xml", .text = "<svg xmlns=\"http://www.w3.org/2000/svg\"/>", .want = null },
        .{ .path = "a.pdf", .text = "%PDF-1.7\n\x00", .want = null },
    }) |k| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = k.path, .data = k.text });
        var d = try Document.open(gpa, std.testing.io, tmp.dir, k.path);
        defer d.deinit();
        try std.testing.expectEqual(k.want, kindOf(&d));
    }
}

test "whole (#499 review): a decoder's size saturated, never a panic" {
    try std.testing.expectEqual(512, whole(511.6));
    try std.testing.expectEqual(0, whole(-3));
    try std.testing.expectEqual(std.math.maxInt(u64), whole(std.math.inf(f32)));
    try std.testing.expectEqual(std.math.maxInt(u64), whole(3e38));
    _ = whole(std.math.nan(f32));
}
