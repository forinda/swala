// SPDX-License-Identifier: MIT

//! What `swala --info` prints and Help › About swala shows (#317): swala's
//! impala in ASCII art beside rows of facts about swala, its build and the
//! system, laid out as neofetch lays them out
//! (https://github.com/dylanaraps/neofetch): the art in the logo's colors,
//! a title and a rule, `Label: value` rows with their labels in color, and
//! the terminal's 16 colors as swatches. Facts are read from files under a
//! root (`/` on a real system, a fixture folder in tests: `etc/os-release`,
//! `proc/cpuinfo`, `proc/meminfo`, `proc/uptime`, os-release(5), proc(5))
//! and the environment; a fact that can't be told leaves its row out.
//! Nothing private: no user or host names, `~` for the home folder.

const std = @import("std");
const builtin = @import("builtin");

/// One fact: its JSON key, its label, its value.
pub const Row = struct { key: []const u8, label: []const u8, value: []const u8 };

/// How output is colored: not at all, the 16 ANSI colors, or 24-bit.
pub const Color = enum { none, ansi16, truecolor };

pub const Rgb = struct { r: u8, g: u8, b: u8 };

/// The logo's colors (assets/logo.svg): the coat's amber, the horns', the
/// blaze's yellow and the inner ears' dark brown (the eyes and nose here:
/// the logo's near-black would vanish on a dark terminal).
pub const amber: Rgb = .{ .r = 0xF5, .g = 0x9E, .b = 0x0B };
pub const horn: Rgb = .{ .r = 0xE2, .g = 0xE8, .b = 0xF0 };
pub const blaze: Rgb = .{ .r = 0xFD, .g = 0xE0, .b = 0x47 };
pub const dark: Rgb = .{ .r = 0x7C, .g = 0x2D, .b = 0x12 };

/// The impala, filled with letters as neofetch draws a distribution's
/// logo, and per character which color it's drawn in: `h` horn, `a`
/// amber, `y` blaze, `e` dark (the inner ears, eyes and nose); a space none.
pub const art = [_][]const u8{
    "      .MM                  MM.      ",
    "     MMM=                  =MMM     ",
    "    MMM=                    =MMM    ",
    "   MMM=                      =MMM   ",
    "   MMM=                      =MMM   ",
    "   =MMM                      MMM=   ",
    "    =MMM                    MMM=    ",
    "     =MMM                  MMM=     ",
    "      =MMM  .+osssYsso+.  MMM=      ",
    "       =MMMosssssYYsssssoMMM=       ",
    "  .:+++++oMMosssYYsssssoMMo+++++:.  ",
    ".+hhhhhhh+ossssssYYsssssso+hhhhhhh+.",
    "`+hhhhhhh+osssssYYssssssso+hhhhhhh+'",
    "  `:+++++ossNNsssYYsssNNsso+++++:'  ",
    "       `osssssssYYssssssssso'       ",
    "        `osssssssYsssssssso'        ",
    "         `osssssYsssssssso'         ",
    "          `osssssssssssso'          ",
    "           `osssssssssso'           ",
    "            `oddddddddo'            ",
    "              `dddddd'              ",
};
pub const art_mask = [_][]const u8{
    "      hhh                  hhh      ",
    "     hhhh                  hhhh     ",
    "    hhhh                    hhhh    ",
    "   hhhh                      hhhh   ",
    "   hhhh                      hhhh   ",
    "   hhhh                      hhhh   ",
    "    hhhh                    hhhh    ",
    "     hhhh                  hhhh     ",
    "      hhhh  haaaaayaaaah  hhhh      ",
    "       hhhhaaaaaayyaaaaaahhhh       ",
    "  haaaaaaahhaaaayyaaaaaahhaaaaaaah  ",
    "haeeeeeeeaaaaaaaayyaaaaaaaaeeeeeeeah",
    "aaeeeeeeeaaaaaaayyaaaaaaaaaeeeeeeeaa",
    "  aaaaaaaaaaeeaaayyaaaeeaaaaaaaaaa  ",
    "       aaaaaaaaayyaaaaaaaaaaa       ",
    "        aaaaaaaaayaaaaaaaaaa        ",
    "         aaaaaaayaaaaaaaaaa         ",
    "          aaaaaaaaaaaaaaaa          ",
    "           aaaaaaaaaaaaaa           ",
    "            aaeeeeeeeeaa            ",
    "              aeeeeeea              ",
};
pub const art_width = art[0].len;
/// Between the art and the rows.
pub const gap = 3;

comptime {
    for (art, art_mask) |l, m| if (l.len != art_width or m.len != art_width) @compileError("art lines differ in width");
}

// --- reading the system

/// os-release's `PRETTY_NAME`, else its `NAME`, unquoted.
pub fn osName(text: []const u8) ?[]const u8 {
    return value(text, "PRETTY_NAME") orelse value(text, "NAME");
}

fn value(text: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, key) or line.len <= key.len or line[key.len] != '=') continue;
        const v = std.mem.trim(u8, line[key.len + 1 ..], " \t\r");
        const unq = if (v.len >= 2 and (v[0] == '"' or v[0] == '\'') and v[v.len - 1] == v[0]) v[1 .. v.len - 1] else v;
        return if (unq.len == 0) null else unq;
    }
    return null;
}

/// What /proc/cpuinfo says: its model (the first), how many threads, the
/// fastest clock it lists in MHz.
pub const Cpu = struct { model: []const u8, threads: usize, mhz: ?f64 };

pub fn cpu(text: []const u8) ?Cpu {
    var out: Cpu = .{ .model = "", .threads = 0, .mhz = null };
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const k = std.mem.trim(u8, line[0..colon], " \t");
        const v = std.mem.trim(u8, line[colon + 1 ..], " \t\r");
        if (std.mem.eql(u8, k, "processor")) out.threads += 1;
        if (std.mem.eql(u8, k, "model name") and out.model.len == 0) out.model = v;
        if (std.mem.eql(u8, k, "cpu MHz")) if (std.fmt.parseFloat(f64, v)) |m| {
            if (out.mhz == null or m > out.mhz.?) out.mhz = m;
        } else |_| {};
    }
    return if (out.model.len == 0) null else out;
}

/// `model` tidied as neofetch shows it: "(R)", "(TM)", "CPU", a stated
/// clock ("@ 2.40GHz") and an integrated GPU (" w/ …") left out, spaces
/// single.
pub fn tidyModel(buf: []u8, model: []const u8) []const u8 {
    var m = model;
    if (std.mem.indexOf(u8, m, " w/ ")) |at| m = m[0..at];
    if (std.mem.indexOf(u8, m, " @ ")) |at| m = m[0..at];
    var w: std.Io.Writer = .fixed(buf);
    var words = std.mem.tokenizeScalar(u8, m, ' ');
    var first = true;
    while (words.next()) |word| {
        var x = word;
        for ([_][]const u8{ "(R)", "(TM)", "(tm)", "(r)" }) |mark| {
            if (std.mem.endsWith(u8, x, mark)) x = x[0 .. x.len - mark.len];
        }
        if (x.len == 0 or std.mem.eql(u8, x, "CPU") or std.mem.eql(u8, x, "Processor")) continue;
        if (!first) w.writeByte(' ') catch break;
        w.writeAll(x) catch break;
        first = false;
    }
    return w.buffered();
}

/// /proc/meminfo's total and used (total less available), in KiB.
pub const Memory = struct { used_kib: u64, total_kib: u64 };

pub fn memory(text: []const u8) ?Memory {
    const total = kib(text, "MemTotal") orelse return null;
    const avail = kib(text, "MemAvailable") orelse return null;
    return .{ .used_kib = total -| avail, .total_kib = total };
}

fn kib(text: []const u8, key: []const u8) ?u64 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, key) or line.len <= key.len or line[key.len] != ':') continue;
        var nums = std.mem.tokenizeAny(u8, line[key.len + 1 ..], " \t");
        return std.fmt.parseInt(u64, nums.next() orelse return null, 10) catch null;
    }
    return null;
}

/// /proc/uptime's first number, whole seconds.
pub fn uptime(text: []const u8) ?u64 {
    var it = std.mem.tokenizeAny(u8, text, " \n");
    const first = it.next() orelse return null;
    const secs = std.fmt.parseFloat(f64, first) catch return null;
    if (!std.math.isFinite(secs) or secs < 0) return null;
    return @intFromFloat(secs);
}

/// `secs` in words as neofetch puts it: "2 days, 3 hours, 12 mins",
/// minutes always when there are no days.
pub fn duration(buf: []u8, secs: u64) []const u8 {
    const days = secs / 86400;
    const hours = secs / 3600 % 24;
    const mins = secs / 60 % 60;
    var w: std.Io.Writer = .fixed(buf);
    var parts: usize = 0;
    const put = struct {
        fn f(wr: *std.Io.Writer, n: *usize, count: u64, one: []const u8, many: []const u8) void {
            if (n.* > 0) wr.writeAll(", ") catch {};
            wr.print("{d} {s}", .{ count, if (count == 1) one else many }) catch {};
            n.* += 1;
        }
    }.f;
    if (days > 0) put(&w, &parts, days, "day", "days");
    if (hours > 0) put(&w, &parts, hours, "hour", "hours");
    if (mins > 0 or days == 0) put(&w, &parts, mins, "min", "mins");
    return w.buffered();
}

/// `k` KiB as a size: MiB whole below a GiB, else GiB to a tenth.
pub fn size(buf: []u8, k: u64) []const u8 {
    if (k < 1024 * 1024) return std.fmt.bufPrint(buf, "{d} MiB", .{k / 1024}) catch "";
    const tenths = (k * 10 + 512 * 1024) / (1024 * 1024);
    return std.fmt.bufPrint(buf, "{d}.{d} GiB", .{ tenths / 10, tenths % 10 }) catch "";
}

/// A version in `text` (a program's `--version`): the first word that
/// starts with a digit and has a dot, trailing punctuation off.
pub fn versionIn(text: []const u8) ?[]const u8 {
    const line = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
    var words = std.mem.tokenizeAny(u8, line, " \t(),");
    while (words.next()) |word| {
        if (word.len == 0 or !std.ascii.isDigit(word[0]) or std.mem.indexOfScalar(u8, word, '.') == null) continue;
        const end = std.mem.indexOfNone(u8, word, "0123456789.") orelse word.len;
        return std.mem.trimEnd(u8, word[0..end], ".");
    }
    return null;
}

/// `path` with the home folder as `~`.
pub fn tilde(buf: []u8, path: []const u8, home: ?[]const u8) []const u8 {
    const h = std.mem.trimEnd(u8, home orelse return path, "/");
    if (h.len == 0 or !std.mem.startsWith(u8, path, h)) return path;
    if (path.len != h.len and path[h.len] != '/') return path;
    return std.fmt.bufPrint(buf, "~{s}", .{path[h.len..]}) catch path;
}

// --- the command line

/// `--info`'s flags: `--json`, `--color always|never|auto`.
pub const Flags = struct {
    json: bool = false,
    color: enum { auto, always, never } = .auto,
};

/// The flags after `--info`; null on one it doesn't take.
pub fn parseFlags(args: []const []const u8) ?Flags {
    var f: Flags = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--json")) {
            f.json = true;
            continue;
        }
        const val: []const u8 = if (std.mem.startsWith(u8, arg, "--color=")) arg["--color=".len..] else if (std.mem.eql(u8, arg, "--color")) blk: {
            i += 1;
            break :blk if (i < args.len) args[i] else return null;
        } else return null;
        f.color = std.meta.stringToEnum(@TypeOf(f.color), val) orelse return null;
    }
    return f;
}

/// The color to print in: none when not asked (`never`, `NO_COLOR` set,
/// or `auto` and stdout not a terminal or a dumb one); else 24-bit when
/// `COLORTERM` says so, the 16 otherwise.
pub fn pickColor(f: Flags, tty: bool, env: *const std.process.Environ.Map) Color {
    switch (f.color) {
        .never => return .none,
        .auto => {
            if (!tty) return .none;
            if (env.get("NO_COLOR")) |v| if (v.len > 0) return .none;
            if (env.get("TERM")) |t| if (std.mem.eql(u8, t, "dumb")) return .none;
        },
        .always => {},
    }
    const ct = env.get("COLORTERM") orelse "";
    return if (std.mem.eql(u8, ct, "truecolor") or std.mem.eql(u8, ct, "24bit")) .truecolor else .ansi16;
}

// --- drawing

/// The 16 colors xterm starts with: for the nearest to a color in 16.
const xterm16 = [16]Rgb{
    .{ .r = 0, .g = 0, .b = 0 },       .{ .r = 205, .g = 0, .b = 0 },   .{ .r = 0, .g = 205, .b = 0 },   .{ .r = 205, .g = 205, .b = 0 },
    .{ .r = 0, .g = 0, .b = 238 },     .{ .r = 205, .g = 0, .b = 205 }, .{ .r = 0, .g = 205, .b = 205 }, .{ .r = 229, .g = 229, .b = 229 },
    .{ .r = 127, .g = 127, .b = 127 }, .{ .r = 255, .g = 0, .b = 0 },   .{ .r = 0, .g = 255, .b = 0 },   .{ .r = 255, .g = 255, .b = 0 },
    .{ .r = 92, .g = 92, .b = 255 },   .{ .r = 255, .g = 0, .b = 255 }, .{ .r = 0, .g = 255, .b = 255 }, .{ .r = 255, .g = 255, .b = 255 },
};

/// The nearest of the 16 to `c`: its index.
pub fn nearest16(c: Rgb) u4 {
    var best: u4 = 0;
    var best_d: u32 = std.math.maxInt(u32);
    for (xterm16, 0..) |x, i| {
        const dr = @as(i32, c.r) - x.r;
        const dg = @as(i32, c.g) - x.g;
        const db = @as(i32, c.b) - x.b;
        const d: u32 = @intCast(dr * dr + dg * dg + db * db);
        if (d < best_d) {
            best_d = d;
            best = @intCast(i);
        }
    }
    return best;
}

fn fg(w: *std.Io.Writer, color: Color, c: Rgb) !void {
    switch (color) {
        .none => {},
        .truecolor => try w.print("\x1b[38;2;{d};{d};{d}m", .{ c.r, c.g, c.b }),
        .ansi16 => {
            const i = nearest16(c);
            try w.print("\x1b[{d}m", .{if (i < 8) 30 + @as(u8, i) else 90 + @as(u8, i) - 8});
        },
    }
}

fn reset(w: *std.Io.Writer, color: Color) !void {
    if (color != .none) try w.writeAll("\x1b[0m");
}

fn maskColor(m: u8) ?Rgb {
    return switch (m) {
        'h' => horn,
        'a' => amber,
        'y' => blaze,
        'e' => dark,
        else => null,
    };
}

/// One line of the art, colored by its mask.
fn artLine(w: *std.Io.Writer, color: Color, i: usize) !void {
    const body = std.mem.trimEnd(u8, art[i], " ");
    var last: ?u8 = null;
    for (body, art_mask[i][0..body.len]) |ch, m| {
        if (color != .none and m != ' ' and m != last) if (maskColor(m)) |c| try fg(w, color, c);
        try w.writeByte(ch);
        if (m != ' ') last = m;
    }
    try reset(w, color);
    try w.splatByteAll(' ', art_width - body.len);
}

/// The text column's lines: title, rule, rows, then (in color) a blank
/// line and two rows of swatches; how many there are.
fn columnLen(rows: []const Row, color: Color) usize {
    return 2 + rows.len + @as(usize, if (color == .none) 0 else 3);
}

fn columnLine(w: *std.Io.Writer, title: []const u8, rows: []const Row, color: Color, i: usize, room: usize) !void {
    if (i == 0) {
        if (color != .none) try w.writeAll("\x1b[1m");
        try fg(w, color, amber);
        try clean(w, title);
        return reset(w, color);
    }
    if (i == 1) {
        for (0..try std.unicode.utf8CountCodepoints(title)) |_| try w.writeByte('-');
        return;
    }
    if (i < 2 + rows.len) {
        const r = rows[i - 2];
        try fg(w, color, amber);
        try clean(w, r.label);
        try w.writeByte(':');
        try reset(w, color);
        try w.writeByte(' ');
        return cleanCut(w, r.value, room -| (r.label.len + 2));
    }
    const k = i - 2 - rows.len;
    if (k == 0) return;
    // The terminal's own colors: normal, then bright.
    for (0..8) |c| {
        try w.print("\x1b[{d}m███", .{(if (k == 1) @as(usize, 30) else 90) + c});
        if (c < 7) try w.writeByte(' ');
    }
    try w.writeAll("\x1b[0m");
}

/// `text` as the terminal may be given it: control characters (C0, DEL,
/// C1) and bytes that aren't UTF-8 as `?`. Rows hold what files, the
/// environment and a running swala said (a folder's name, a branch, a
/// server's): an escape among them would move the cursor, retitle the
/// window or worse.
fn clean(w: *std.Io.Writer, text: []const u8) !void {
    return cleanCut(w, text, std.math.maxInt(usize));
}

/// `clean`, at most `room` characters: one more cut, its last an
/// ellipsis. (A character a column: a wide one counts one.)
fn cleanCut(w: *std.Io.Writer, text: []const u8, room: usize) !void {
    if (room == 0) return;
    const whole = chars(text) <= room;
    var left = if (whole) room else room - 1;
    var i: usize = 0;
    while (i < text.len) : (left -= 1) {
        if (left == 0) return w.writeAll("\u{2026}");
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch {
            try w.writeByte('?');
            i += 1;
            continue;
        };
        const cp = if (i + len <= text.len) std.unicode.utf8Decode(text[i .. i + len]) catch null else null;
        const c = cp orelse {
            try w.writeByte('?');
            i += 1;
            continue;
        };
        if (c < 0x20 or (c >= 0x7f and c < 0xa0)) try w.writeByte('?') else try w.writeAll(text[i .. i + len]);
        i += len;
    }
}

/// How many characters `clean` writes for `text`.
fn chars(text: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (n += 1) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const ok = i + len <= text.len and if (std.unicode.utf8Decode(text[i .. i + len])) |_| true else |_| false;
        i += if (ok) len else 1;
    }
    return n;
}

/// The most columns a row is given beside the art: past it, the art goes
/// above only when the terminal can't hold this much; a longer row is
/// cut ("20 (typescript, emmet, …").
const max_column = 60;

/// Its widest line, in columns (labels and values as code points), at
/// most `max_column`.
fn columnWidth(title: []const u8, rows: []const Row) usize {
    var most = std.unicode.utf8CountCodepoints(title) catch title.len;
    for (rows) |r| most = @max(most, r.label.len + 2 + chars(r.value));
    return @min(@max(most, 8 * 4 - 1), @max(max_column, 8 * 4 - 1));
}

/// The art and `rows` under `title`, side by side when `width` columns
/// hold both, else the art above them; `color` as asked.
pub fn render(w: *std.Io.Writer, title: []const u8, rows: []const Row, color: Color, width: usize) !void {
    const n = columnLen(rows, color);
    if (width >= art_width + gap + columnWidth(title, rows)) {
        for (0..@max(art.len, n)) |i| {
            if (i < art.len) try artLine(w, color, i) else try w.splatByteAll(' ', art_width);
            if (i < n) {
                try w.splatByteAll(' ', gap);
                try columnLine(w, title, rows, color, i, width - art_width - gap);
            }
            try trimmedEnd(w);
            try w.writeByte('\n');
        }
        return;
    }
    for (0..art.len) |i| {
        try artLine(w, color, i);
        try trimmedEnd(w);
        try w.writeByte('\n');
    }
    try w.writeByte('\n');
    for (0..n) |i| {
        try columnLine(w, title, rows, color, i, width);
        try w.writeByte('\n');
    }
}

/// Spaces at the end of what's buffered taken off (an art line padded
/// to its width, nothing beside it).
fn trimmedEnd(w: *std.Io.Writer) !void {
    while (w.end > 0 and w.buffer[w.end - 1] == ' ') w.end -= 1;
}

/// `rows` as one JSON object, `title` as "swala" and each row by its key.
pub fn json(w: *std.Io.Writer, title: []const u8, rows: []const Row) !void {
    var s: std.json.Stringify = .{ .writer = w, .options = .{ .whitespace = .indent_2 } };
    try s.beginObject();
    try s.objectField("swala");
    try s.write(title);
    for (rows) |r| {
        try s.objectField(r.key);
        // A row read from the system (a shell's --version, a file) may
        // not be UTF-8: JSON must be.
        try s.beginWriteRaw();
        try jsonString(w, r.value);
        s.endWriteRaw();
    }
    try s.endObject();
    try w.writeByte('\n');
}

/// `text` as a JSON string, each byte that isn't part of UTF-8 as
/// U+FFFD.
fn jsonString(w: *std.Io.Writer, text: []const u8) !void {
    try w.writeByte('"');
    var start: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        if (n > 0 and i + n <= text.len and std.unicode.utf8ValidateSlice(text[i .. i + n])) {
            i += n;
            continue;
        }
        try std.json.Stringify.encodeJsonStringChars(text[start..i], .{}, w);
        try w.writeAll("\\ufffd");
        i += 1;
        start = i;
    }
    try std.json.Stringify.encodeJsonStringChars(text[start..], .{}, w);
    try w.writeByte('"');
}

// --- the rows

/// What the build says of itself (build.zig's options).
pub const Build = struct {
    version: []const u8,
    commit: []const u8 = "",
    mode: []const u8 = @tagName(builtin.mode),
    date: []const u8 = "",
    zig: []const u8 = builtin.zig_version_string,
    zui: []const u8 = "",
    tree_sitter: []const u8 = "",
    ghostty: []const u8 = "",
};

/// The build's rows: Build, Built, zui, Libraries.
pub fn buildRows(a: std.mem.Allocator, out: *std.ArrayList(Row), b: Build) !void {
    try out.append(a, .{ .key = "build", .label = "Build", .value = if (b.commit.len > 0)
        try std.fmt.allocPrint(a, "{s} ({s}), {s}", .{ b.version, b.commit, b.mode })
    else
        try std.fmt.allocPrint(a, "{s}, {s}", .{ b.version, b.mode }) });
    try out.append(a, .{ .key = "built", .label = "Built", .value = if (b.date.len > 0)
        try std.fmt.allocPrint(a, "{s} with Zig {s}", .{ b.date, b.zig })
    else
        try std.fmt.allocPrint(a, "with Zig {s}", .{b.zig}) });
    if (b.zui.len > 0) try out.append(a, .{ .key = "zui", .label = "zui", .value = b.zui });
    var libs: std.ArrayList(u8) = .empty;
    if (b.tree_sitter.len > 0) try libs.print(a, "tree-sitter {s}", .{b.tree_sitter});
    if (b.ghostty.len > 0) try libs.print(a, "{s}libghostty-vt {s}", .{ if (libs.items.len > 0) ", " else "", b.ghostty });
    if (libs.items.len > 0) try out.append(a, .{ .key = "libraries", .label = "Libraries", .value = libs.items });
}

/// Where the system is read: files under `root` (`/`), the environment,
/// the parent process (for the terminal), the shell's version when the
/// caller asked it (`$SHELL --version`).
pub const System = struct {
    root: std.Io.Dir,
    env: *const std.process.Environ.Map,
    parent: ?i32 = null,
    shell_version: ?[]const u8 = null,
};

/// The system's rows: OS, Kernel, Uptime, Desktop, Terminal, Shell, CPU,
/// Memory; each left out when it can't be told.
pub fn systemRows(a: std.mem.Allocator, io: std.Io, out: *std.ArrayList(Row), sys: System) !void {
    if (try read(a, io, sys.root, "etc/os-release")) |t| if (osName(t)) |name|
        try out.append(a, .{ .key = "os", .label = "OS", .value = try std.fmt.allocPrint(a, "{s} {t}", .{ name, builtin.cpu.arch }) });
    if (try read(a, io, sys.root, "proc/sys/kernel/osrelease")) |t| {
        const k = std.mem.trim(u8, t, " \n");
        if (k.len > 0) try out.append(a, .{ .key = "kernel", .label = "Kernel", .value = k });
    }
    if (try read(a, io, sys.root, "proc/uptime")) |t| if (uptime(t)) |secs| {
        var buf: [64]u8 = undefined;
        try out.append(a, .{ .key = "uptime", .label = "Uptime", .value = try a.dupe(u8, duration(&buf, secs)) });
    };
    if (desktop(a, sys.env)) |d| try out.append(a, .{ .key = "desktop", .label = "Desktop", .value = try d });
    if (try terminal(a, io, sys)) |t| try out.append(a, .{ .key = "terminal", .label = "Terminal", .value = t });
    if (sys.env.get("SHELL")) |sh| if (sh.len > 0) {
        const name = std.fs.path.basename(sh);
        try out.append(a, .{ .key = "shell", .label = "Shell", .value = if (sys.shell_version) |v| try std.fmt.allocPrint(a, "{s} {s}", .{ name, v }) else name });
    };
    if (try read(a, io, sys.root, "proc/cpuinfo")) |t| if (cpu(t)) |c| {
        var buf: [256]u8 = undefined;
        const model = tidyModel(&buf, c.model);
        var line: std.ArrayList(u8) = .empty;
        try line.print(a, "{s} ({d})", .{ model, c.threads });
        const max_khz: ?f64 = if (try read(a, io, sys.root, "sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq")) |f|
            (std.fmt.parseFloat(f64, std.mem.trim(u8, f, " \n")) catch null)
        else
            null;
        const mhz = if (max_khz) |k| k / 1000 else c.mhz;
        if (mhz) |m| try line.print(a, " @ {d:.1}GHz", .{m / 1000});
        try out.append(a, .{ .key = "cpu", .label = "CPU", .value = line.items });
    };
    if (try read(a, io, sys.root, "proc/meminfo")) |t| if (memory(t)) |m| {
        var ub: [32]u8 = undefined;
        var tb: [32]u8 = undefined;
        try out.append(a, .{ .key = "memory", .label = "Memory", .value = try std.fmt.allocPrint(a, "{s} / {s}", .{ size(&ub, m.used_kib), size(&tb, m.total_kib) }) });
    };
}

/// A file under `root`, at most 1 MiB, read to its end (/proc's files
/// say they're empty); null when it can't be read.
pub fn read(a: std.mem.Allocator, io: std.Io, root: std.Io.Dir, path: []const u8) !?[]const u8 {
    const f = root.openFile(io, path, .{}) catch return null;
    defer f.close(io);
    var buf: [4096]u8 = undefined;
    var r = f.readerStreaming(io, &buf);
    return r.interface.allocRemaining(a, .limited(1 << 20)) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

/// The desktop (`XDG_CURRENT_DESKTOP`'s last name) and its session's
/// kind: "GNOME (Wayland)".
fn desktop(a: std.mem.Allocator, env: *const std.process.Environ.Map) ?error{OutOfMemory}![]const u8 {
    const names = env.get("XDG_CURRENT_DESKTOP") orelse return null;
    var it = std.mem.splitBackwardsScalar(u8, names, ':');
    const name = it.next() orelse return null;
    if (name.len == 0) return null;
    const session = env.get("XDG_SESSION_TYPE") orelse (if (env.get("WAYLAND_DISPLAY") != null) "wayland" else "");
    const kind: []const u8 = if (std.ascii.eqlIgnoreCase(session, "wayland")) "Wayland" else if (std.ascii.eqlIgnoreCase(session, "x11")) "X11" else "";
    return if (kind.len > 0) std.fmt.allocPrint(a, "{s} ({s})", .{ name, kind }) else a.dupe(u8, name);
}

/// Programs between the terminal and swala, passed over when the
/// terminal is looked for up the parent processes.
const between = [_][]const u8{ "sh", "bash", "zsh", "fish", "dash", "ksh", "mksh", "tcsh", "csh", "nu", "elvish", "xonsh", "login", "sudo", "su", "swala", "env" };

/// The terminal: `TERM_PROGRAM` (and its version), else the first
/// parent process (up to 8 above) that isn't a shell or swala.
fn terminal(a: std.mem.Allocator, io: std.Io, sys: System) !?[]const u8 {
    if (sys.env.get("TERM_PROGRAM")) |t| if (t.len > 0) {
        if (sys.env.get("TERM_PROGRAM_VERSION")) |v| if (v.len > 0) return try std.fmt.allocPrint(a, "{s} {s}", .{ t, v });
        return t;
    };
    var pid = sys.parent orelse return null;
    for (0..8) |_| {
        var buf: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "proc/{d}/stat", .{pid}) catch return null;
        const stat = try read(a, io, sys.root, path) orelse return null;
        // "pid (comm) state ppid …": the name may hold spaces and parens.
        const open = std.mem.indexOfScalar(u8, stat, '(') orelse return null;
        const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return null;
        if (close < open) return null;
        const comm = stat[open + 1 .. close];
        const passed = for (between) |b| {
            if (std.mem.eql(u8, comm, b)) break true;
        } else std.mem.startsWith(u8, comm, "-"); // a login shell
        if (!passed) return if (comm.len > 0) comm else null;
        var rest = std.mem.tokenizeScalar(u8, stat[close + 1 ..], ' ');
        _ = rest.next(); // state
        pid = std.fmt.parseInt(i32, rest.next() orelse return null, 10) catch return null;
        if (pid <= 1) return null;
    }
    return null;
}

/// /proc/self/status's `VmRSS`, KiB: what swala holds in memory.
pub fn residentKib(status: []const u8) ?u64 {
    return kib(status, "VmRSS");
}

/// How long a process has been up: /proc/<pid>/stat's start time (clock
/// ticks after boot, field 22) against the system's uptime.
// ponytail: ticks taken as 100 a second (USER_HZ on every Linux build
// swala runs on); sysconf(_SC_CLK_TCK) if one differs.
pub fn processUp(stat: []const u8, system_up: u64) ?u64 {
    const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return null;
    var fields = std.mem.tokenizeScalar(u8, stat[close + 1 ..], ' ');
    // Field 3 (state) is the first after the name; 22 is 19 later.
    var i: usize = 3;
    while (fields.next()) |f| : (i += 1) if (i == 22) {
        const ticks = std.fmt.parseInt(u64, std.mem.trim(u8, f, " \n"), 10) catch return null;
        return system_up -| ticks / 100;
    };
    return null;
}

/// A settings layer found: its folder and whose it is.
pub const Layer = struct { path: []const u8, kind: []const u8 };

/// What a running swala says of itself: in its window (About) and to
/// `swala --info` over `--remote`.
pub const Running = struct {
    rss_kib: ?u64 = null,
    files: usize = 0,
    up_secs: ?u64 = null,
    /// config's `font`: families, a comma between.
    font: []const u8 = "",
    font_size: f32 = 0,
    theme: []const u8 = "",
    dark: bool = true,
    high_contrast: bool = false,
    keymap: []const u8 = "",
    /// Each "name version" (or the program's name).
    servers: []const []const u8 = &.{},
    plugins: []const []const u8 = &.{},
    layers: []const Layer = &.{},
    folder: ?[]const u8 = null,
    trusted: bool = false,
    branch: ?[]const u8 = null,
    home: ?[]const u8 = null,
};

/// The running swala's rows: swala, Font, Theme, Keymap, Servers,
/// Plugins, Settings, Folder; each left out when there's nothing to say.
pub fn runningRows(a: std.mem.Allocator, out: *std.ArrayList(Row), r: Running) !void {
    var line: std.ArrayList(u8) = .empty;
    if (r.rss_kib) |k| {
        var b: [32]u8 = undefined;
        try line.appendSlice(a, size(&b, k));
    }
    try line.print(a, "{s}{d} file{s} open", .{ if (line.items.len > 0) ", " else "", r.files, if (r.files == 1) "" else "s" });
    if (r.up_secs) |u| {
        var b: [64]u8 = undefined;
        try line.print(a, ", up {s}", .{duration(&b, u)});
    }
    try out.append(a, .{ .key = "running", .label = "swala", .value = line.items });
    var fams = std.mem.tokenizeScalar(u8, r.font, ',');
    if (fams.next()) |first_raw| {
        const first = std.mem.trim(u8, first_raw, " ");
        var v: std.ArrayList(u8) = .empty;
        try v.appendSlice(a, first);
        if (r.font_size > 0) try v.print(a, " {d}", .{r.font_size});
        if (fams.next()) |fb| try v.print(a, " (fallback {s})", .{std.mem.trim(u8, fb, " ")});
        try out.append(a, .{ .key = "font", .label = "Font", .value = v.items });
    }
    if (r.theme.len > 0) {
        var name = try a.dupe(u8, r.theme);
        if (name.len > 0) name[0] = std.ascii.toUpper(name[0]);
        try out.append(a, .{ .key = "theme", .label = "Theme", .value = try std.fmt.allocPrint(a, "{s} ({s}), high contrast {s}", .{ name, if (r.dark) "dark" else "light", if (r.high_contrast) "on" else "off" }) });
    }
    if (r.keymap.len > 0) try out.append(a, .{ .key = "keymap", .label = "Keymap", .value = r.keymap });
    if (r.servers.len > 0) try out.append(a, .{ .key = "servers", .label = "Servers", .value = try std.mem.join(a, ", ", r.servers) });
    try out.append(a, .{ .key = "plugins", .label = "Plugins", .value = if (r.plugins.len == 0) "none" else try std.fmt.allocPrint(a, "{d} ({s})", .{ r.plugins.len, try std.mem.join(a, ", ", r.plugins) }) });
    if (r.layers.len > 0) {
        var v: std.ArrayList(u8) = .empty;
        for (r.layers, 0..) |l, i| {
            var b: [std.fs.max_path_bytes]u8 = undefined;
            try v.print(a, "{s}{s} ({s})", .{ if (i > 0) ", " else "", tilde(&b, l.path, r.home), l.kind });
        }
        try out.append(a, .{ .key = "settings", .label = "Settings", .value = v.items });
    }
    if (r.folder) |f| {
        var b: [std.fs.max_path_bytes]u8 = undefined;
        var v: std.ArrayList(u8) = .empty;
        try v.print(a, "{s} ({s})", .{ tilde(&b, f, r.home), if (r.trusted) "trusted" else "restricted" });
        if (r.branch) |br| try v.print(a, ", git {s}", .{br});
        try out.append(a, .{ .key = "folder", .label = "Folder", .value = v.items });
    }
}

const testing = std.testing;

test "info (#317): os-release's pretty name, unquoted; NAME when there's none; nothing when neither" {
    try testing.expectEqualStrings("Ubuntu 26.04 LTS", osName(@embedFile("testdata/info/etc/os-release")).?);
    try testing.expectEqualStrings("Arch Linux", osName("NAME='Arch Linux'\nID=arch\n").?);
    try testing.expectEqual(null, osName("ID=x\nPRETTY_NAME=\"\"\n"));
}

test "info (#317): /proc/cpuinfo's model, threads and fastest clock; the model tidied" {
    const c = cpu(@embedFile("testdata/info/proc/cpuinfo")).?;
    try testing.expectEqual(4, c.threads);
    try testing.expectApproxEqAbs(4400.0, c.mhz.?, 0.01);
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("AMD Ryzen 7 7840U", tidyModel(&buf, c.model));
    try testing.expectEqualStrings("Intel Core i7-8550U", tidyModel(&buf, "Intel(R) Core(TM) i7-8550U CPU @ 1.80GHz"));
    try testing.expectEqual(null, cpu("flags: x\n"));
}

test "info (#317): memory used and total from /proc/meminfo; uptime in words; sizes" {
    const m = memory(@embedFile("testdata/info/proc/meminfo")).?;
    try testing.expectEqual(32098712, m.total_kib);
    try testing.expectEqual(32098712 - 21854520, m.used_kib);
    try testing.expectEqual(null, memory("MemTotal: 10 kB\n"));
    try testing.expectEqual(11523, uptime(@embedFile("testdata/info/proc/uptime")).?);
    try testing.expectEqual(null, uptime("nan 1\n"));
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("3 hours, 12 mins", duration(&buf, 11523));
    try testing.expectEqualStrings("0 mins", duration(&buf, 59));
    try testing.expectEqualStrings("1 min", duration(&buf, 61));
    try testing.expectEqualStrings("2 days, 1 hour", duration(&buf, 2 * 86400 + 3600 + 30));
    try testing.expectEqualStrings("30.6 GiB", size(&buf, 32098712));
    try testing.expectEqualStrings("142 MiB", size(&buf, 142 * 1024 + 7));
}

test "info (#317): a program's version from its --version; the home folder as ~" {
    try testing.expectEqualStrings("5.9", versionIn("zsh 5.9 (x86_64-ubuntu-linux-gnu)\n").?);
    try testing.expectEqualStrings("5.2.37", versionIn("GNU bash, version 5.2.37(1)-release (x86_64-pc-linux-gnu)\nCopyright").?);
    try testing.expectEqualStrings("4.0.2", versionIn("fish, version 4.0.2").?);
    try testing.expectEqual(null, versionIn("no version here\n1.2 on line two"));
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("~/dev/x", tilde(&buf, "/home/u/dev/x", "/home/u/"));
    try testing.expectEqualStrings("~", tilde(&buf, "/home/u", "/home/u"));
    try testing.expectEqualStrings("/home/uu/x", tilde(&buf, "/home/uu/x", "/home/u"));
    try testing.expectEqualStrings("/srv/x", tilde(&buf, "/srv/x", null));
}

const sample = [_]Row{
    .{ .key = "build", .label = "Build", .value = "0.5.0 (a1b2c3d), ReleaseSafe" },
    .{ .key = "os", .label = "OS", .value = "Ubuntu 26.04 LTS x86_64" },
    .{ .key = "folder", .label = "Folder", .value = "~/dev/projekt (trusted), git main" },
};

test "info (#317): plain, wide: the art beside the title, a rule as long, the rows; no color, no swatches, no trailing spaces" {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try render(&w, "swala 0.5.0", &sample, .none, 120);
    const out = w.buffered();
    try testing.expect(std.mem.indexOf(u8, out, "\x1b") == null);
    var lines = std.mem.splitScalar(u8, out, '\n');
    try testing.expectEqualStrings(art[0] ++ "   swala 0.5.0", lines.next().?);
    try testing.expectEqualStrings(art[1] ++ "   -----------", lines.next().?);
    try testing.expectEqualStrings(art[2] ++ "   Build: 0.5.0 (a1b2c3d), ReleaseSafe", lines.next().?);
    var n: usize = 3;
    while (lines.next()) |l| : (n += 1) if (l.len > 0) try testing.expect(l[l.len - 1] != ' ');
    try testing.expectEqual(art.len + 1, n); // the last line's newline
}

test "info (#317): plain, narrow: the art above the rows, nothing beside it" {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try render(&w, "swala 0.5.0", &sample, .none, 40);
    var lines = std.mem.splitScalar(u8, w.buffered(), '\n');
    for (art) |a| try testing.expectEqualStrings(std.mem.trimEnd(u8, a, " "), lines.next().?);
    try testing.expectEqualStrings("", lines.next().?);
    try testing.expectEqualStrings("swala 0.5.0", lines.next().?);
    try testing.expectEqualStrings("-----------", lines.next().?);
    try testing.expectEqualStrings("Build: 0.5.0 (a1b2c3d), ReleaseSafe", lines.next().?);
}

test "info: a long row (20 plugins) cut to the terminal's width with an ellipsis, the art still beside the rest; whole in the JSON" {
    var names: [20][]const u8 = undefined;
    for (&names, 0..) |*n, i| n.* = ([_][]const u8{ "typescript", "emmet", "zig", "claude", "markdown" })[i % 5];
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var rows: std.ArrayList(Row) = .empty;
    try rows.appendSlice(arena.allocator(), &sample);
    try runningRows(arena.allocator(), &rows, .{ .files = 1, .plugins = &names });
    for ([_]usize{ 120, 60 }) |width| {
        var buf: [8192]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try render(&w, "swala 0.5.0", rows.items, .none, width);
        const out = w.buffered();
        var cut = false;
        var lines = std.mem.splitScalar(u8, out, '\n');
        while (lines.next()) |l| {
            try testing.expect(try std.unicode.utf8CountCodepoints(l) <= width);
            if (std.mem.indexOf(u8, l, "Plugins: 20 (typescript, emmet") != null) cut = std.mem.endsWith(u8, l, "\u{2026}");
        }
        try testing.expect(cut);
        // Wide, the art beside the rows all the same.
        if (width == 120) try testing.expect(std.mem.startsWith(u8, out, art[0] ++ "   swala 0.5.0"));
    }
    var buf: [8192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try json(&w, "swala 0.5.0", rows.items);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "markdown, typescript, emmet, zig, claude, markdown)\"") != null);
}

test "info (#317): in color, the labels and title in amber (24-bit or its nearest of 16), the art by its mask, two rows of swatches" {
    var buf: [8192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try render(&w, "swala 0.5.0", &sample, .truecolor, 120);
    const tc = w.buffered();
    try testing.expect(std.mem.indexOf(u8, tc, "\x1b[38;2;245;158;11mBuild:\x1b[0m 0.5.0") != null);
    try testing.expect(std.mem.indexOf(u8, tc, "\x1b[38;2;245;158;11m+osss\x1b[38;2;253;224;71mY\x1b[38;2;245;158;11msso+") != null);
    try testing.expect(std.mem.indexOf(u8, tc, "\x1b[30m███ \x1b[31m███") != null);
    try testing.expect(std.mem.indexOf(u8, tc, "\x1b[97m███\x1b[0m") != null);
    w = .fixed(&buf);
    try render(&w, "swala 0.5.0", &sample, .ansi16, 120);
    const a16 = w.buffered();
    try testing.expect(std.mem.indexOf(u8, a16, "38;2") == null);
    try testing.expect(std.mem.indexOf(u8, a16, "\x1b[33mBuild:\x1b[0m") != null);
}

test "info (#317 review): the JSON is valid UTF-8 whatever a row holds" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try json(&w, "swala", &.{.{ .key = "shell", .label = "Shell", .value = "zsh \xff\xfe 5.9 \"q\" é" }});
    try testing.expect(std.unicode.utf8ValidateSlice(w.buffered()));
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, w.buffered(), .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("zsh \u{fffd}\u{fffd} 5.9 \"q\" é", parsed.value.object.get("shell").?.string);
}

test "info (#317): the JSON: swala's title and each row by its key" {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try json(&w, "swala 0.5.0", &sample);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, w.buffered(), .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("swala 0.5.0", parsed.value.object.get("swala").?.string);
    try testing.expectEqualStrings("Ubuntu 26.04 LTS x86_64", parsed.value.object.get("os").?.string);
    try testing.expectEqual(4, parsed.value.object.count());
}

test "info (#317): the build's rows: version, commit and mode; date and Zig; zui; the libraries" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rows: std.ArrayList(Row) = .empty;
    try buildRows(a, &rows, .{ .version = "0.5.0", .commit = "a1b2c3d", .mode = "ReleaseSafe", .date = "2026-12-17", .zig = "0.17.0", .zui = "0.9.0", .tree_sitter = "0.27.2", .ghostty = "vt-1.1.0" });
    try testing.expectEqualStrings("0.5.0 (a1b2c3d), ReleaseSafe", rows.items[0].value);
    try testing.expectEqualStrings("2026-12-17 with Zig 0.17.0", rows.items[1].value);
    try testing.expectEqualStrings("0.9.0", rows.items[2].value);
    try testing.expectEqualStrings("tree-sitter 0.27.2, libghostty-vt vt-1.1.0", rows.items[3].value);
    // Nothing known past the version: those rows only.
    rows.clearRetainingCapacity();
    try buildRows(a, &rows, .{ .version = "0.5.0", .mode = "Debug", .zig = "0.17.0" });
    try testing.expectEqual(2, rows.items.len);
    try testing.expectEqualStrings("0.5.0, Debug", rows.items[0].value);
    try testing.expectEqualStrings("with Zig 0.17.0", rows.items[1].value);
}

fn valueOf(rows: []const Row, key: []const u8) ?[]const u8 {
    for (rows) |r| if (std.mem.eql(u8, r.key, key)) return r.value;
    return null;
}

test "info (#317): the system's rows read from a root's files and the environment" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var root = try std.Io.Dir.cwd().openDir(testing.io, "src/testdata/info", .{});
    defer root.close(testing.io);
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("XDG_CURRENT_DESKTOP", "ubuntu:GNOME");
    try env.put("XDG_SESSION_TYPE", "wayland");
    try env.put("SHELL", "/usr/bin/zsh");
    var rows: std.ArrayList(Row) = .empty;
    try systemRows(a, testing.io, &rows, .{ .root = root, .env = &env, .parent = 100, .shell_version = "5.9" });
    try testing.expectEqualStrings("Ubuntu 26.04 LTS " ++ @tagName(builtin.cpu.arch), valueOf(rows.items, "os").?);
    try testing.expectEqualStrings("7.0.0-48-generic", valueOf(rows.items, "kernel").?);
    try testing.expectEqualStrings("3 hours, 12 mins", valueOf(rows.items, "uptime").?);
    try testing.expectEqualStrings("GNOME (Wayland)", valueOf(rows.items, "desktop").?);
    // zsh passed over: the terminal is its parent.
    try testing.expectEqualStrings("ptyxis-agent", valueOf(rows.items, "terminal").?);
    try testing.expectEqualStrings("zsh 5.9", valueOf(rows.items, "shell").?);
    try testing.expectEqualStrings("AMD Ryzen 7 7840U (4) @ 5.1GHz", valueOf(rows.items, "cpu").?);
    try testing.expectEqualStrings("9.8 GiB / 30.6 GiB", valueOf(rows.items, "memory").?);
    // TERM_PROGRAM says so first.
    try env.put("TERM_PROGRAM", "WezTerm");
    rows.clearRetainingCapacity();
    try systemRows(a, testing.io, &rows, .{ .root = root, .env = &env, .parent = 100 });
    try testing.expectEqualStrings("WezTerm", valueOf(rows.items, "terminal").?);
    try testing.expectEqualStrings("zsh", valueOf(rows.items, "shell").?);
}

test "info (#317): a root with nothing in it: no rows, never \"unknown\"" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var rows: std.ArrayList(Row) = .empty;
    try systemRows(arena.allocator(), testing.io, &rows, .{ .root = tmp.dir, .env = &env, .parent = 100 });
    try testing.expectEqual(0, rows.items.len);
}

test "info (#317): swala's own memory and time up from /proc/self" {
    try testing.expectEqual(145408, residentKib("Name:\tswala\nVmPeak:\t 900 kB\nVmRSS:\t  145408 kB\n").?);
    try testing.expectEqual(null, residentKib("Name:\tswala\n"));
    // Started 9000 s after boot (900000 ticks), the system up 11523 s.
    const stat = "4242 (swa la) S 1 4242 4242 0 -1 4194560 1 0 0 0 5 3 0 0 20 0 4 0 900000 1000 50";
    try testing.expectEqual(2523, processUp(stat, 11523).?);
    try testing.expectEqual(null, processUp("4242 (x) S 1", 10));
}

test "info (#317): the running swala's rows: memory, files and time up; font and fallback; theme; servers; plugins; layers and folder under ~" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rows: std.ArrayList(Row) = .empty;
    try runningRows(a, &rows, .{
        .rss_kib = 145408,
        .files = 6,
        .up_secs = 2460,
        .font = "JetBrains Mono, Noto Sans",
        .font_size = 13,
        .theme = "default",
        .dark = true,
        .keymap = "vscode",
        .servers = &.{ "zls 0.15.0", "typescript-language-server 6.1.0" },
        .plugins = &.{ "typescript", "emmet", "zig" },
        .layers = &.{ .{ .path = "/home/u/.config/swala", .kind = "user" }, .{ .path = "/etc/xdg/swala", .kind = "machine" } },
        .folder = "/home/u/dev/project",
        .trusted = true,
        .branch = "main",
        .home = "/home/u",
    });
    try testing.expectEqualStrings("142 MiB, 6 files open, up 41 mins", valueOf(rows.items, "running").?);
    try testing.expectEqualStrings("JetBrains Mono 13 (fallback Noto Sans)", valueOf(rows.items, "font").?);
    try testing.expectEqualStrings("Default (dark), high contrast off", valueOf(rows.items, "theme").?);
    try testing.expectEqualStrings("vscode", valueOf(rows.items, "keymap").?);
    try testing.expectEqualStrings("zls 0.15.0, typescript-language-server 6.1.0", valueOf(rows.items, "servers").?);
    try testing.expectEqualStrings("3 (typescript, emmet, zig)", valueOf(rows.items, "plugins").?);
    try testing.expectEqualStrings("~/.config/swala (user), /etc/xdg/swala (machine)", valueOf(rows.items, "settings").?);
    try testing.expectEqualStrings("~/dev/project (trusted), git main", valueOf(rows.items, "folder").?);
    // Little known: those rows only.
    rows.clearRetainingCapacity();
    try runningRows(a, &rows, .{ .files = 1 });
    try testing.expectEqualStrings("1 file open", valueOf(rows.items, "running").?);
    // In the JSON, apart from the title.
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try json(&w, "swala 0.5.0", rows.items);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, w.buffered(), .{ .duplicate_field_behavior = .@"error" });
    defer parsed.deinit();
    try testing.expectEqualStrings("swala 0.5.0", parsed.value.object.get("swala").?.string);
    try testing.expectEqualStrings("1 file open", parsed.value.object.get("running").?.string);
    try testing.expectEqual(null, valueOf(rows.items, "font"));
    try testing.expectEqual(null, valueOf(rows.items, "folder"));
    try testing.expectEqualStrings("none", valueOf(rows.items, "plugins").?);
}

test "info (#317): --info's flags" {
    try testing.expectEqual(Flags{}, parseFlags(&.{}).?);
    try testing.expectEqual(Flags{ .json = true, .color = .never }, parseFlags(&.{ "--color", "never", "--json" }).?);
    try testing.expectEqual(Flags{ .color = .always }, parseFlags(&.{"--color=always"}).?);
    try testing.expectEqual(null, parseFlags(&.{"--color"}));
    try testing.expectEqual(null, parseFlags(&.{ "--color", "sometimes" }));
    try testing.expectEqual(null, parseFlags(&.{"file.txt"}));
}

test "info (#317): color: plain when piped, with NO_COLOR, a dumb terminal or --color never; 24-bit when COLORTERM says; --color always over all but its depth" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try testing.expectEqual(Color.ansi16, pickColor(.{}, true, &env));
    try testing.expectEqual(Color.none, pickColor(.{}, false, &env));
    try testing.expectEqual(Color.ansi16, pickColor(.{ .color = .always }, false, &env));
    try env.put("COLORTERM", "truecolor");
    try testing.expectEqual(Color.truecolor, pickColor(.{}, true, &env));
    try testing.expectEqual(Color.none, pickColor(.{ .color = .never }, true, &env));
    try env.put("NO_COLOR", "1");
    try testing.expectEqual(Color.none, pickColor(.{}, true, &env));
    try testing.expectEqual(Color.truecolor, pickColor(.{ .color = .always }, true, &env));
    try env.put("NO_COLOR", "");
    try env.put("TERM", "dumb");
    try testing.expectEqual(Color.none, pickColor(.{}, true, &env));
}

test "info (#317): files that say they're empty, as /proc's do, read whole" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = (try read(arena.allocator(), testing.io, std.Io.Dir.cwd(), "/proc/self/status")).?;
    try testing.expect(residentKib(t) != null);
}

test "info (#317): a row's control characters (a folder named with an escape) aren't sent to the terminal" {
    const evil = [_]Row{.{ .key = "folder", .label = "Fol\x1bder", .value = "~/x\x1b]0;pwned\x07\x1b[2J\xc2\x9b31m\nnext \xff ok" }};
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try render(&w, "swala", &evil, .none, 120);
    const out = w.buffered();
    try testing.expect(std.mem.indexOfAny(u8, out, "\x1b\x07") == null);
    try testing.expect(std.mem.indexOf(u8, out, "\xc2\x9b") == null);
    try testing.expect(std.mem.indexOf(u8, out, "Fol?der: ~/x?]0;pwned??[2J?31m?next ? ok") != null);
}
