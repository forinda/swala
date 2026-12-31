// SPDX-License-Identifier: MIT

//! Audio files played in their tab (#659), as a video plays (#655): a
//! WAV that zui's `media.load` decodes, shown in the image page's place
//! (`image_view.zig` decodes it off the frame thread and owns this
//! page's `Play`) as a player: the file's name, the time, play/pause, a
//! seek bar and the volume, as the HTML audio element's controls and
//! GNOME's players are.
//!
//! Its sound goes through a `zui.audio.Audio` of its own (the desktop's
//! sound server, PulseAudio or pipewire-pulse; zui's manual backend in
//! tests) as a stream this page fills (`fill`): the decoded samples
//! read at their rate, linearly resampled to the mix's 48 kHz, their
//! first two channels (mono to both), the position kept here, so the
//! time shown and a seek are exact. Nothing plays until asked; leaving
//! the tab pauses it (`image_view.afterBuild`). With no sound server,
//! Play is off and says why.
//!
//! Keys to the focused player, the video player's: Space and K play and
//! pause, J and L 10 s back and on, Left and Right 5 s, Home and End the
//! start and the end, Up and Down the volume, M mutes. For screen readers one
//! `group` node "Audio: beep.wav, 0:02", its value "Paused, 0:00 of
//! 0:02", its keys in its description, the controls inside.
//!
//! Spec: https://html.spec.whatwg.org/multipage/media.html#attr-media-controls
// ponytail: the controls drawn here from zui's button and slider until
// zui has an audio player widget (forinda/z-ui#1094), then that; one
// sound server connection per audio tab played (an `Audio` each:
// nothing outlives its samples); WAV only until zui decodes more
// (forinda/z-ui#990, #991, #1095, #1096, #992).

const std = @import("std");
const zui = @import("zui");
const View = @import("../view.zig").View;

/// A decoded sound: `zui.audio`'s.
pub const Pcm = zui.audio.Pcm;

/// A page's playback: its `Audio`, the samples it reads (borrowed from
/// the page's media, which outlives it), the position. Made by
/// `create` and never moved (the audio thread holds it).
pub const Play = struct {
    gpa: std.mem.Allocator,
    audio: zui.audio.Audio,
    pcm: Pcm,
    /// Where it plays, in the sound's frames, an f64's bits: written by
    /// the audio thread as it plays and by the frame's seeks.
    pos: std.atomic.Value(u64) = .init(0),
    /// The stream playing (paused or not); null before the first play.
    voice: ?zui.audio.Voice = null,
    paused: bool = false,
    /// 0 to 1.
    volume: f32 = 1,
    /// The volume Unmute goes back to.
    unmuted: f32 = 1,

    /// A playback of `pcm` (borrowed), its `Audio` started (connecting
    /// on its thread).
    pub fn create(gpa: std.mem.Allocator, pcm: Pcm, opts: zui.audio.Audio.Options) error{ OutOfMemory, Malformed }!*Play {
        if (pcm.rate == 0 or pcm.channels == 0) return error.Malformed;
        const p = try gpa.create(Play);
        p.* = .{ .gpa = gpa, .audio = .init(gpa, opts), .pcm = pcm };
        p.audio.start();
        return p;
    }

    /// Stops its `Audio` (the thread joined: nothing reads the samples
    /// after) and frees it.
    pub fn destroy(p: *Play) void {
        p.audio.deinit();
        p.gpa.destroy(p);
    }

    /// The position in the sound's frames.
    pub fn position(p: *const Play) f64 {
        return @bitCast(p.pos.load(.acquire));
    }

    /// The position and the length in nanoseconds.
    pub fn positionNs(p: *const Play) i64 {
        return framesNs(p, p.position());
    }
    pub fn lengthNs(p: *const Play) i64 {
        return framesNs(p, @floatFromInt(p.pcm.frames()));
    }

    fn framesNs(p: *const Play, frames: f64) i64 {
        // Rounded: the resampler's steps add up a hair short.
        return @intFromFloat(@round(frames / @as(f64, @floatFromInt(p.pcm.rate)) * std.time.ns_per_s / std.time.ns_per_us) * std.time.ns_per_us);
    }

    /// Whether it's playing (not paused, not ended).
    pub fn playing(p: *Play) bool {
        const v = p.voice orelse return false;
        return !p.paused and p.audio.playing(v);
    }

    /// Whether a sound server is there (or still being reached).
    pub fn available(p: *const Play) bool {
        return p.audio.status() != .unavailable;
    }

    /// Plays or pauses; at the end, plays from the start.
    pub fn toggle(p: *Play) zui.audio.Error!void {
        if (p.voice) |v| if (p.audio.playing(v)) {
            p.paused = !p.paused;
            p.audio.pause(v, p.paused);
            return;
        };
        if (p.position() >= @as(f64, @floatFromInt(p.pcm.frames()))) p.seekNs(0);
        p.voice = try p.audio.stream(.{ .ctx = p, .fill = fill }, .{ .volume = p.volume });
        p.paused = false;
    }

    /// Paused, if playing.
    pub fn pause(p: *Play) void {
        if (!p.playing()) return;
        p.paused = true;
        p.audio.pause(p.voice.?, true);
    }

    /// To `ns` from the start, held to the sound.
    pub fn seekNs(p: *Play, ns: i64) void {
        const frames: f64 = @floatFromInt(p.pcm.frames());
        const at = std.math.clamp(@as(f64, @floatFromInt(ns)) / std.time.ns_per_s * @as(f64, @floatFromInt(p.pcm.rate)), 0, frames);
        p.pos.store(@bitCast(at), .release);
    }

    /// The volume, 0 to 1.
    pub fn setVolume(p: *Play, volume: f32) void {
        p.volume = std.math.clamp(volume, 0, 1);
        if (p.volume > 0) p.unmuted = p.volume;
        if (p.voice) |v| p.audio.setVolume(v, p.volume);
    }
};

/// The stream's callback, on the audio thread: `out`'s stereo frames at
/// the mix's rate from the samples at the position, linearly
/// interpolated; fewer than asked at the end (the voice ends). A seek
/// made meanwhile wins over the position it reached.
fn fill(ctx: *anyopaque, out: []f32) usize {
    const p: *Play = @ptrCast(@alignCast(ctx));
    const start = p.pos.load(.acquire);
    const n = p.pcm.frames();
    const ch: usize = p.pcm.channels;
    const step = @as(f64, @floatFromInt(p.pcm.rate)) / zui.audio.rate;
    var at: f64 = @bitCast(start);
    var i: usize = 0;
    const want = out.len / zui.audio.channels;
    while (i < want and at < @as(f64, @floatFromInt(n))) : (i += 1) {
        const k: usize = @intFromFloat(at);
        const k1 = @min(k + 1, n - 1);
        const t: f32 = @floatCast(at - @floor(at));
        for (0..zui.audio.channels) |c| {
            const sc = @min(c, ch - 1);
            const a = p.pcm.samples[k * ch + sc];
            const b = p.pcm.samples[k1 * ch + sc];
            out[i * zui.audio.channels + c] = a + (b - a) * t;
        }
        at += step;
    }
    _ = p.pos.cmpxchgStrong(start, @bitCast(@min(at, @as(f64, @floatFromInt(n)))), .acq_rel, .acquire);
    return i;
}

/// What the player's region says its keys are.
const keys = "Space or K plays and pauses, J and L go 10 seconds back and on, Left and Right 5, Home and End the start and the end, Up and Down the volume, M mutes";

/// The player over `area` for `pl`, named `name`; returns its id (the
/// caller gives it the hidden text's keys).
pub fn build(v: *View, f: *zui.Ui.Frame, area: zui.DrawList.Rect, pl: *Play, name: []const u8, clock: *const fn (std.mem.Allocator, i64) error{OutOfMemory}![]const u8) !zui.Id {
    const here = @src();
    const id = f.id(here, 0);
    const s = f.scale;
    const c = f.theme.colors;
    const length = pl.lengthNs();
    const wall_len = try clock(f.arena, length);
    // Keys first: the controls drawn after show what they did.
    for (f.events, 0..) |e, n| if (e == .key and e.key.pressed and f.targets[n] == id) {
        const k = e.key;
        if (k.mods.ctrl or k.mods.alt or k.mods.super) continue;
        const now = pl.positionNs();
        switch (k.sym) {
            .space, .k => if (!k.repeat) toggle(v, pl, name),
            .j => pl.seekNs(now - 10 * std.time.ns_per_s),
            .l => pl.seekNs(now + 10 * std.time.ns_per_s),
            .left => pl.seekNs(now - 5 * std.time.ns_per_s),
            .right => pl.seekNs(now + 5 * std.time.ns_per_s),
            .home => pl.seekNs(0),
            .end => pl.seekNs(length),
            .up => pl.setVolume(pl.volume + 0.1),
            .down => pl.setVolume(pl.volume - 0.1),
            .m => if (!k.repeat) pl.setVolume(if (pl.volume == 0) pl.unmuted else 0),
            else => {},
        }
    };
    const playing = pl.playing();
    const at = try clock(f.arena, pl.positionNs());
    const state = if (playing) "Playing" else "Paused";
    try f.beginNode(.{
        .id = id,
        .role = .group,
        .label = try std.fmt.allocPrint(f.arena, "Audio: {s}, {s}", .{ name, wall_len }),
        .value = try std.fmt.allocPrint(f.arena, "{s}, {s} of {s}", .{ state, at, wall_len }),
        .bounds = area,
    });
    defer f.endNode();
    for (f.semantics.nodes.items) |*n| if (n.id == id) {
        n.description = keys;
        break;
    };
    const i = try f.interact(id, area, .{ .click = true, .focus = true });
    _ = i;
    const ch = zui.widgets.controlHeight(f);
    const pad = @round(f.theme.spacing.lg * s);
    const w = @min(@max(0, area.w - 2 * pad), 480 * s);
    const x = area.x + (area.w - w) / 2;
    var y = area.y + @max(pad, area.h / 2 - 2 * ch);
    try zui.widgets.label(f, .{ .x = x, .y = y, .w = w, .h = ch }, name, .{ .role = .heading });
    y += ch + pad / 2;
    try zui.widgets.label(f, .{ .x = x, .y = y, .w = w, .h = ch }, try std.fmt.allocPrint(f.arena, "{s} / {s}", .{ at, wall_len }), .{ .color = c.text_muted });
    y += ch + pad / 2;
    const off = !pl.available();
    if (try zui.widgets.iconButton(f, @src(), .{ .x = x, .y = y, .w = ch, .h = ch }, if (playing) zui.icons.lucide.pause else zui.icons.lucide.play, if (playing) "Pause" else "Play", .{ .disabled = off })) toggle(v, pl, name);
    var secs: f32 = @floatCast(@as(f64, @floatFromInt(pl.positionNs())) / std.time.ns_per_s);
    const total: f32 = @floatCast(@as(f64, @floatFromInt(length)) / std.time.ns_per_s);
    if (try zui.widgets.slider(f, @src(), .{ .x = x + ch + pad / 2, .y = y, .w = @max(0, w - ch - pad / 2), .h = ch }, "Seek", &secs, 0, total, .{ .step = 5 }))
        pl.seekNs(@intFromFloat(@as(f64, secs) * std.time.ns_per_s));
    y += ch + pad / 2;
    const muted = pl.volume == 0;
    if (try zui.widgets.iconButton(f, @src(), .{ .x = x, .y = y, .w = ch, .h = ch }, if (muted) zui.icons.lucide.volume_x else zui.icons.lucide.volume_2, if (muted) "Unmute" else "Mute", .{})) pl.setVolume(if (muted) pl.unmuted else 0);
    var vol = pl.volume;
    const vw = @min(w - ch - pad / 2, 200 * s);
    if (try zui.widgets.slider(f, @src(), .{ .x = x + ch + pad / 2, .y = y, .w = @max(0, vw), .h = ch }, "Volume", &vol, 0, 1, .{ .step = 0.1 })) pl.setVolume(vol);
    if (off) {
        y += ch + pad / 2;
        try zui.widgets.label(f, .{ .x = x, .y = y, .w = w, .h = ch }, "No sound server: swala plays sound through PulseAudio or PipeWire.", .{ .color = c.text_muted });
    }
    // The time moves while it plays.
    if (playing) f.redrawIn(100);
    return id;
}

fn toggle(v: *View, pl: *Play, name: []const u8) void {
    pl.toggle() catch |e| v.say(.warning, "{s} can't be played: {s}", .{ name, switch (e) {
        error.NoAudio => "there's no sound server (PulseAudio or PipeWire).",
        error.OutOfMemory => "there wasn't the memory.",
        else => "the sound server took no more sounds.",
    } });
}
