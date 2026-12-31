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
//! A video (#655: WebM, Matroska, MP4 and QuickTime that zui decodes,
//! in a binary file) is read the same way, its poster decoded on the
//! thread with the subtitle files beside it (`readCaptions`), then
//! played by zui's `videoPlayer` in the text's place: paused on its
//! poster until asked (Space, K, a click), its keys taken from the
//! hidden text as the image's are, an `image` node "Video: clip.webm,
//! 64 by 48 pixels" whose value is its state and time.
//!
//! Spec: https://developer.gnome.org/hig/patterns/containers/image-views.html,
//! https://html.spec.whatwg.org/multipage/media.html#attr-media-controls
// ponytail: no checkerboard under transparency, and Ctrl+Plus/Minus/0
// zoom the font, not the image: zui's `imageView` doesn't say where it
// drew nor take a zoom from outside yet (forinda/z-ui#1013); then both.
// ponytail: each tab shown decodes at once on its own thread, copies the
// file (up to 256 MiB) first and keeps its pixels while open (a JPEG
// 2000's working memory is larger still): one decode at a time, from the
// mapping, and the pixels of tabs not shown dropped past a total, when
// that matters.
// ponytail (#655): a video is read whole (256 MiB at most, zui's
// `Video.open` takes bytes) and its frames decoded on the frame's thread
// (zui's `Player.update`); no sound (zui decodes none yet); captions
// only from side files (`<name>.vtt`, `<name>.<lang>.srt`), not a
// Matroska file's own text tracks; fullscreen builds nothing but the
// player, so swala's own keys (Ctrl+W, Ctrl+Tab) wait until Escape.

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;
const Document = @import("../Document.zig");
const Rope = @import("../rope.zig").Rope;
const tabs = @import("tabs.zig");
const audio_view = @import("audio_view.zig");

/// What `media.load` is given: zui's budget.
pub const options: zui.media.LoadOptions = .{};

/// The image format `d` holds, by its first bytes: null for a text file,
/// a PDF, bytes no decoder knows, or a file changed since it was saved.
/// Most raster signatures count in a binary file or one named as an
/// image; BMP's and ICO's, two loose bytes, only in one so named (a text
/// file starting "BM" isn't a bitmap); an SVG only in a `.svg`. A video
/// (#655) is one too: it plays in the same page.
pub fn kindOf(d: *const Document) ?zui.media.Kind {
    if (@constCast(d).modified()) return null;
    var head: [4096]u8 = undefined;
    const got = d.editor.buffer.text.copy(0, &head);
    const kind = zui.media.sniff(got) orelse return null;
    const ext = std.fs.path.extension(d.path);
    return switch (kind) {
        // Documents aren't pictures. Videos (#655) and sounds (#659)
        // play, in a binary file (or one named as an image).
        .pdf, .xps => null,
        .svg => if (std.ascii.eqlIgnoreCase(ext, ".svg")) kind else null,
        .bmp, .ico => if (named(ext)) kind else null,
        else => if (d.binary() or named(ext)) kind else null,
    };
}

/// Whether `kind` is a video's (#655): played, not drawn.
pub fn isVideo(kind: ?zui.media.Kind) bool {
    return switch (kind orelse return false) {
        .test_video, .webm, .matroska, .mp4, .quicktime => true,
        else => false,
    };
}

/// Whether `kind` is a sound's (#659): played in `audio_view`.
pub fn isAudio(kind: ?zui.media.Kind) bool {
    return kind == .wav;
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
    io: std.Io,
    text: Rope,
    /// The file's path (owned): a video's side subtitle files are beside it.
    path: []u8,
    wake: ?Rope.Done,
    thread: std.Thread = undefined,
    state: std.atomic.Value(State) = .init(.running),
    result: zui.media.LoadError!zui.media.Media = error.Unsupported,
    captions: []Caption = &.{},

    const State = enum(u8) { running, done, abandoned };

    fn run(j: *Job) void {
        j.result = decode(j.gpa, &j.text);
        j.text.deinit();
        const video = if (j.result) |m| m.value == .video else |_| false;
        if (video) j.captions = readCaptions(j.gpa, j.io, j.path) catch &.{};
        if (j.state.cmpxchgStrong(.running, .done, .acq_rel, .acquire) == null) {
            if (j.wake) |w| w.call(w.ctx);
            return;
        }
        // Nobody waits for it any more.
        j.free();
    }

    /// Everything it holds freed, itself too.
    fn free(j: *Job) void {
        if (j.result) |*m| m.deinit(j.gpa) else |_| {}
        freeCaptions(j.gpa, j.captions);
        j.gpa.free(j.path);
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
    /// A video's player (#655), made once its media is in; it borrows
    /// `media`'s video. Retired with it.
    player: ?zui.widgets.VideoView = null,
    retired_player: ?zui.widgets.VideoView = null,
    /// A video's side subtitle files (#655), read with it.
    captions: []Caption = &.{},
    retired_captions: []Caption = &.{},
    /// A video: its refusals worded for one (#655 review).
    video: bool = false,
    /// The player's failure mid-play said (#655 review).
    failed_said: bool = false,
    /// The frame serial its player was last built in: a playing video
    /// not built in a frame is paused (`afterBuild`).
    built: u64 = 0,
    /// A sound's playback (#659), made once its media is in; it reads
    /// `media`'s samples. Retired with it.
    play: ?*audio_view.Play = null,
    retired_play: ?*audio_view.Play = null,
    /// A sound: its refusals worded for one (#659).
    audio: bool = false,

    /// A decode still running is left to finish alone.
    pub fn deinit(p: *Page) void {
        p.drop();
        p.freeRetired();
        if (p.player) |*pl| pl.deinit();
        if (p.play) |pl| pl.destroy();
        if (p.media) |*m| m.deinit(p.gpa);
        freeCaptions(p.gpa, p.captions);
        p.* = undefined;
    }

    /// The media replaced earlier freed: its player first (it borrows
    /// the video), then the media, then its captions.
    fn freeRetired(p: *Page) void {
        if (p.retired_play) |pl| pl.destroy();
        p.retired_play = null;
        if (p.retired_player) |*pl| pl.deinit();
        p.retired_player = null;
        if (p.retired) |*m| m.deinit(p.gpa);
        p.retired = null;
        freeCaptions(p.gpa, p.retired_captions);
        p.retired_captions = &.{};
    }

    /// The decode let go: left to its thread if running, else freed.
    fn drop(p: *Page) void {
        const j = p.job orelse return;
        p.job = null;
        // The handle copied first: once abandoned, the thread may free `j`.
        const t = j.thread;
        if (j.state.cmpxchgStrong(.running, .abandoned, .acq_rel, .acquire) == null) return t.detach();
        j.thread.join();
        j.free();
    }

    /// Takes a finished decode, or waits for one when `block`.
    fn finish(p: *Page, block: bool, serial: u64) void {
        const j = p.job orelse return;
        if (!block and j.state.load(.acquire) != .done) return;
        j.thread.join();
        p.job = null;
        defer {
            p.gpa.free(j.path);
            p.gpa.destroy(j);
        }
        if (p.media) |m| {
            p.freeRetired(); // from an earlier frame: drawn and gone
            p.retired = m;
            p.retired_player = p.player;
            p.retired_play = p.play;
            p.retired_captions = p.captions;
            p.retired_at = serial;
        }
        p.media = null;
        p.player = null;
        p.play = null;
        p.captions = j.captions;
        p.said = false;
        p.failed_said = false;
        p.media = j.result catch |e| {
            if (p.audio) {
                p.why = switch (e) {
                    error.TooLarge => "It's too large: more than 256 MiB, or longer than swala reads (about 6 minutes of stereo).",
                    error.Malformed => "It's damaged: it can't be read as the format it says it is.",
                    error.Unsupported => "Its format isn't one swala plays yet (it plays WAV).",
                    error.OutOfMemory => "There wasn't the memory to read it.",
                };
                return;
            }
            if (p.video) {
                p.why = switch (e) {
                    error.TooLarge => "It's too large: more than 256 MiB.",
                    error.Malformed => "It's damaged: it can't be read as the format it says it is.",
                    error.Unsupported => "Its video codec isn't one swala decodes yet (it plays VP8 and VP9).",
                    error.OutOfMemory => "There wasn't the memory to read it.",
                };
                return;
            }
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
        p.video = isVideo(kindOf(d));
        p.audio = isAudio(kindOf(d));
        const j = p.gpa.create(Job) catch {
            p.why = "There wasn't the memory to read it.";
            return;
        };
        const path = p.gpa.dupe(u8, d.path) catch {
            p.gpa.destroy(j);
            p.why = "There wasn't the memory to read it.";
            return;
        };
        j.* = .{ .gpa = p.gpa, .io = d.io, .text = d.editor.buffer.text.clone(), .path = path, .wake = wake };
        j.thread = std.Thread.spawn(.{}, Job.run, .{j}) catch {
            j.text.deinit();
            p.gpa.free(path);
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
    if (p.retired != null and p.retired_at != f.serial) p.freeRetired();
    p.finish(false, f.serial);
    p.start(d, if (v.files) |fs| fs.wake else null);
    const c = f.theme.colors;
    const s = f.scale;
    try f.draw(.{ .rect = .{ .bounds = rect, .color = c.background } });
    const name = try std.fmt.allocPrint(f.arena, "{f}", .{std.unicode.fmtUtf8(std.fs.path.basename(d.path))});
    if (p.why.len > 0) {
        // Shown as it would be without the viewer from the next frame.
        if (!p.said) v.say(.warning, "{s} can't be {s}. {s}", .{ name, if (p.video or p.audio) "played" else "shown as an image", p.why });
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
    if (m.value == .video) return buildVideo(v, p, f, area, &m.value.video, name, text_id);
    if (m.value == .sound) {
        if (p.play == null) p.play = audio_view.Play.create(p.gpa, m.value.sound, v.audio_options) catch |e| {
            p.why = if (e == error.OutOfMemory) "There wasn't the memory to play it." else "It's damaged: it can't be read as the format it says it is.";
            f.redrawIn(0);
            return;
        };
        p.built = f.serial;
        takeKeys(v, f, try audio_view.build(v, f, area, p.play.?, name, clockText), text_id);
        return;
    }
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
    takeKeys(v, f, view_id, text_id);
}

/// The view takes the keys meant for the hidden text (in the active
/// group): asked for it, held by it, or held by nothing; never from the
/// explorer or the tabs.
fn takeKeys(v: *View, f: *zui.Ui.Frame, view_id: zui.Id, text_id: ?zui.Id) void {
    const tid = text_id orelse {
        // Fullscreen: nothing else is built; the player has the keys.
        if (v.video_fullscreen) f.focus(view_id);
        return;
    };
    const now = f.input.?.focused;
    if (now == tid or now == .none or v.focus_text or v.focus_text_now) f.focus(view_id);
}

/// A video (#655) in zui's player over `area`, its player made on first
/// use, the side files' captions offered.
fn buildVideo(v: *View, p: *Page, f: *zui.Ui.Frame, area: zui.DrawList.Rect, vid: *const zui.media.Video, name: []const u8, text_id: ?zui.Id) !void {
    if (p.player == null) p.player = zui.widgets.VideoView.init(p.gpa, vid, .{}) catch {
        p.why = "There wasn't the memory to play it.";
        f.redrawIn(0);
        return;
    };
    const tracks = try f.arena.alloc(zui.widgets.VideoCaptionTrack, p.captions.len);
    for (p.captions, tracks) |*c, *t| t.* = .{ .label = c.label, .track = &c.track };
    const label = try std.fmt.allocPrint(f.arena, "Video: {s}, {d} by {d} pixels", .{ name, vid.width, vid.height });
    const here = @src();
    const view_id = f.id(here, 0);
    const keys = "Space or K plays and pauses, J and L go 10 seconds back and on, Left and Right 5, Home and End the start and the end, F fullscreen";
    // Escape to the player leaves fullscreen (before the player sees it).
    // ponytail: zui's player doesn't take Escape yet; then drop this.
    if (v.video_fullscreen) for (f.events, 0..) |e, n| if (e == .key and e.key.pressed and e.key.sym == .escape and f.targets[n] == view_id and !f.escape_taken) {
        f.escape_taken = true;
        f.window_request = .unfullscreen;
        v.video_fullscreen = false;
    };
    const res = try zui.widgets.videoPlayer(f, here, area, &p.player.?, .{ .label = label, .captions = tracks });
    if (res.fullscreen) |on| v.video_fullscreen = on;
    v.video_built = true;
    p.built = f.serial;
    // Its keys said: its node is begun with its id.
    for (f.semantics.nodes.items) |*n| if (n.id == view_id) {
        n.description = if (tracks.len > 0) keys ++ ", C captions" else keys;
        break;
    };
    const pl = &p.player.?.player;
    if (pl.state == .failed and !p.failed_said) {
        p.failed_said = true;
        v.say(.warning, "{s} stopped playing: a frame couldn't be decoded.", .{name});
    }
    takeKeys(v, f, view_id, text_id);
}

/// Called once a frame after the view is built (#655 review): a
/// fullscreen a video asked for left when no video page was built.
/// A playing video whose page wasn't built (its tab not shown, the
/// window showing something else) is paused.
pub fn afterBuild(v: *View, f: *zui.Ui.Frame) void {
    defer v.video_built = false;
    if (v.video_fullscreen and !v.video_built) {
        f.window_request = .unfullscreen;
        v.video_fullscreen = false;
    }
    const files = v.files orelse return;
    for (files.list.items) |o| {
        const p = o.image orelse continue;
        if (p.built == f.serial) continue;
        if (p.play) |pl| pl.pause();
        const pl = if (p.player) |*x| x else continue;
        if (pl.playing()) pl.player.pause(f.time_ms * std.time.ns_per_ms);
    }
}

/// Fullscreen (#655 follow-up): the shown video over the whole window,
/// its picture fitted in its aspect and centred, on black, nothing else
/// built; false when no video shows (the view builds as usual).
pub fn buildFullscreen(v: *View, f: *zui.Ui.Frame) !bool {
    if (!shown(v)) return false;
    const p = pageOf(v) orelse return false;
    const m = if (p.media) |*m| m else return false;
    if (m.value != .video) return false;
    const rect: zui.DrawList.Rect = .{ .x = 0, .y = 0, .w = f.width, .h = f.height };
    try f.draw(.{ .rect = .{ .bounds = rect, .color = zui.Color.hex(0x000000) } });
    const name = try std.fmt.allocPrint(f.arena, "{f}", .{std.unicode.fmtUtf8(std.fs.path.basename(v.document.?.path))});
    try buildVideo(v, p, f, rect, &m.value.video, name, null);
    return true;
}

/// "0:07", "12:30", "1:02:03": a length as players show it.
fn clockText(a: std.mem.Allocator, ns: i64) error{OutOfMemory}![]const u8 {
    // Rounded without adding: zui saturates a broken length to the
    // largest i64 (#661 review).
    const all: u64 = @intCast(@max(0, ns));
    const t = all / std.time.ns_per_s + @intFromBool(all % std.time.ns_per_s >= std.time.ns_per_s / 2);
    if (t >= 3600) return std.fmt.allocPrint(a, "{d}:{d:0>2}:{d:0>2}", .{ t / 3600, t / 60 % 60, t % 60 });
    return std.fmt.allocPrint(a, "{d}:{d:0>2}", .{ t / 60, t % 60 });
}

/// A video's codec as people write it ("VP8", "AV1").
fn codecName(a: std.mem.Allocator, vid: *const zui.media.Video) ![]const u8 {
    return std.ascii.allocUpperString(a, @tagName(vid.tracks[vid.video_track].codec));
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
    if (m.value == .sound) {
        const pcm = m.value.sound;
        const length = try std.fmt.allocPrint(a, "Length {s}", .{try clockText(a, @intCast(pcm.durationMs() * std.time.ns_per_ms))});
        const hz = try std.fmt.allocPrint(a, "{d} Hz", .{pcm.rate});
        const chans = switch (pcm.channels) {
            1 => "Mono",
            2 => "Stereo",
            else => try std.fmt.allocPrint(a, "{d} channels", .{pcm.channels}),
        };
        return try a.dupe([]const u8, &.{ bytes, length, hz, chans, m.kind.name() });
    }
    if (m.value == .video) {
        const length = try std.fmt.allocPrint(a, "Length {s}", .{try clockText(a, m.value.video.duration_ns)});
        return try a.dupe([]const u8, &.{ dims, bytes, length, try codecName(a, &m.value.video) });
    }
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
    if (isVideo(kind) or isAudio(kind)) return error.NotAnImage;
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

/// A side subtitle file (#655): its name, the captions menu's label,
/// and its cues.
pub const Caption = struct { label: []u8, track: zui.media.subtitles.Track };

/// The side files read for a video at most.
pub const max_captions = 8;

/// The subtitle files beside the video at `path` (`clip.vtt`,
/// `clip.en.srt`: zui's `subtitles.sideFile`), parsed within zui's
/// limits, labelled "Captions" or "Captions (en)" by their language
/// (a second of one label numbered: "Captions 2"), by label; one that can't be read or parsed left out, as is a
/// name that isn't UTF-8. The caller frees them (`freeCaptions`).
pub fn readCaptions(gpa: std.mem.Allocator, io: std.Io, path: []const u8) error{OutOfMemory}![]Caption {
    const subs = zui.media.subtitles;
    var dir = std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(path) orelse ".", .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var list: std.ArrayList(Caption) = .empty;
    errdefer {
        for (list.items) |*c| {
            c.track.deinit();
            gpa.free(c.label);
        }
        list.deinit(gpa);
    }
    var it = dir.iterate();
    while (list.items.len < max_captions) {
        const e = (it.next(io) catch break) orelse break;
        if (e.kind != .file or !std.unicode.utf8ValidateSlice(e.name)) continue;
        const lang = subs.sideFile(path, e.name) orelse continue;
        const limits: subs.Limits = .{};
        const bytes = dir.readFileAlloc(io, e.name, gpa, .limited(limits.max_bytes)) catch |er| switch (er) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer gpa.free(bytes);
        var track = subs.parse(gpa, bytes, limits) catch |er| switch (er) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        errdefer track.deinit();
        const label = if (lang.len == 0) try gpa.dupe(u8, "Captions") else try std.fmt.allocPrint(gpa, "Captions ({s})", .{lang});
        errdefer gpa.free(label);
        try list.append(gpa, .{ .label = label, .track = track });
    }
    std.mem.sort(Caption, list.items, {}, struct {
        fn lt(_: void, x: Caption, y: Caption) bool {
            return std.mem.lessThan(u8, x.label, y.label);
        }
    }.lt);
    // Two with one label (clip.vtt and clip.srt): numbered after the first.
    var i: usize = 1;
    while (i < list.items.len) : (i += 1) {
        if (!std.mem.eql(u8, list.items[i].label, list.items[i - 1].label)) continue;
        var k = i;
        while (k < list.items.len and std.mem.eql(u8, list.items[k].label, list.items[i - 1].label)) : (k += 1) {
            const old = list.items[k].label;
            list.items[k].label = try std.fmt.allocPrint(gpa, "{s} {d}", .{ old, k - i + 2 });
            gpa.free(old);
        }
        i = k;
    }
    return list.toOwnedSlice(gpa);
}

/// Frees what `readCaptions` gave.
pub fn freeCaptions(gpa: std.mem.Allocator, list: []Caption) void {
    for (list) |*c| {
        c.track.deinit();
        gpa.free(c.label);
    }
    gpa.free(list);
}

/// `video_info`'s answer: the video shown, as JSON.
pub fn videoInfo(v: *View, a: std.mem.Allocator) error{ OutOfMemory, NotAVideo }![]const u8 {
    const d = v.document orelse return error.NotAVideo;
    const kind = kindOf(d) orelse return error.NotAVideo;
    if (!isVideo(kind)) return error.NotAVideo;
    const p = pageOf(v) orelse return error.OutOfMemory;
    p.finish(false, std.math.maxInt(u64)); // between frames
    const vid: ?*const zui.media.Video = if (p.media) |*m| (if (m.value == .video) &m.value.video else null) else null;
    const labels = try a.alloc([]const u8, p.captions.len);
    for (p.captions, labels) |c, *l| l.* = c.label;
    var out: std.Io.Writer.Allocating = .init(a);
    var s: std.json.Stringify = .{ .writer = &out.writer };
    const ms = std.time.ns_per_ms;
    s.write(.{
        .kind = kind.name(),
        .codec = if (vid) |x| try codecName(a, x) else "",
        .width = if (vid) |x| x.width else 0,
        .height = if (vid) |x| x.height else 0,
        .bytes = d.editor.buffer.text.len(),
        .duration_ms = if (vid) |x| @divFloor(x.duration_ns, ms) else 0,
        .position_ms = if (p.player) |*pl| @divFloor(pl.player.shown_pts, ms) else 0,
        .playing = if (p.player) |*pl| pl.playing() else false,
        .captions = labels,
        .decoding = p.job != null,
        .why = p.why,
    }) catch return error.OutOfMemory;
    return out.written();
}

/// `audio_info`'s answer (#659): the sound shown, as JSON.
pub fn audioInfo(v: *View, a: std.mem.Allocator) error{ OutOfMemory, NotAudio }![]const u8 {
    const d = v.document orelse return error.NotAudio;
    const kind = kindOf(d) orelse return error.NotAudio;
    if (!isAudio(kind)) return error.NotAudio;
    const p = pageOf(v) orelse return error.OutOfMemory;
    p.finish(false, std.math.maxInt(u64)); // between frames
    const pcm: ?audio_view.Pcm = if (p.media) |m| (if (m.value == .sound) m.value.sound else null) else null;
    var out: std.Io.Writer.Allocating = .init(a);
    var s: std.json.Stringify = .{ .writer = &out.writer };
    const ms = std.time.ns_per_ms;
    s.write(.{
        .kind = kind.name(),
        .rate = if (pcm) |x| x.rate else 0,
        .channels = if (pcm) |x| x.channels else 0,
        .bytes = d.editor.buffer.text.len(),
        .duration_ms = if (pcm) |x| x.durationMs() else 0,
        .position_ms = if (p.play) |pl| @divFloor(pl.positionNs(), ms) else 0,
        .playing = if (p.play) |pl| pl.playing() else false,
        .sound_server = if (p.play) |pl| pl.available() else true,
        .decoding = p.job != null,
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

test "clockText (#661 review): a length zui saturates to the largest i64 doesn't overflow" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("0:07", try clockText(a, 6_600_000_000));
    try std.testing.expectEqualStrings("1:02:03", try clockText(a, 3723 * std.time.ns_per_s));
    try std.testing.expectEqualStrings("0:00", try clockText(a, -5));
    try std.testing.expectEqualStrings("2562047:47:17", try clockText(a, std.math.maxInt(i64)));
}
