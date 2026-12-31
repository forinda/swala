// SPDX-License-Identifier: MIT
//! One command's entry (#482): what the registry, the palette, keymap.json
//! and the permission check read about it. Each area's commands are a
//! list of these (`src/commands/<area>.zig`), joined in `commands.zig`.

const std = @import("std");
const Editor = @import("../Editor.zig");
const Buffer = @import("../Buffer.zig");
const View = @import("../view.zig").View;

pub const Error = Editor.Error || error{
    /// No command has that name.
    UnknownCommand,
    /// Only the person at the keyboard may run it (`trust_folder`: an
    /// agent trusting a folder would let it run programs unasked).
    NotAllowed,
    /// The arguments don't fit the command's schema.
    BadArguments,
    /// The file couldn't be saved (`save`): logged with the reason.
    NotSaved,
    /// A search couldn't start (no threads), or a replace couldn't run:
    /// logged with the reason.
    NotStarted,
    /// The project search is still running.
    Busy,
    /// An untitled document (`save`): not saved; the window asks
    /// where, in the save dialog.
    Untitled,
    /// The file shown isn't an image (`image_info`, #499), or isn't an
    /// SVG (`image_toggle_text`).
    NotAnImage,
    /// The file shown isn't a video (`video_info`, #655).
    NotAVideo,
    /// The file shown isn't a sound (`audio_info`, #659).
    NotAudio,
};

/// Who may run a command other than the person at swala's window.
pub const Who = enum {
    /// Anyone: the window, an agent, a remote client.
    anyone,
    /// The person at swala's window only: trust, a shell, a force push.
    person,
    /// An agent's or a remote client's only in a trusted folder: it
    /// reaches a remote through the user's keys, or changes where.
    trusted_folder,
    /// … only in a trusted folder and repository: its hooks run.
    trusted_repo,
    /// config.json's `pipe` says (`piping.allowed`; a remote client only
    /// under "agents").
    pipe,
};

/// A run's caller and arguments (untrusted, an object).
pub const Call = struct {
    arena: std.mem.Allocator,
    author: Buffer.Author,
    name: []const u8,
    args: std.json.ObjectMap,

    /// The arguments as a JSON value, for handlers that read one.
    pub fn value(c: Call) std.json.Value {
        return .{ .object = c.args };
    }
};

pub const Run = *const fn (v: *View, c: Call) Error!?[]const u8;

/// What a key (or a menu item) bound to the command does, when not
/// `run` as the person with no arguments.
pub const Key = *const fn (v: *View, name: []const u8) Error!void;

pub const Spec = struct {
    name: []const u8,
    description: []const u8,
    /// Its title in the palette (title case, as GNOME's menus); null
    /// leaves it out. No default: a missing one doesn't compile.
    title: ?[]const u8,
    /// JSON Schema of its arguments object.
    args: []const u8 = schema(struct {}),
    run: Run,
    who: Who = .anyone,
    /// Its keys in the default keymap (VS Code's); the other presets
    /// are tables in `keymap.zig`.
    keys: []const []const u8 = &.{},
    /// A `keymap.Action` too: keymap.json and the menus bind it by name.
    /// Needs no arguments.
    action: bool = true,
    /// What its key does in `run`'s place.
    key: ?Key = null,
    /// Its key runs again while held (zoom, the next tab or change).
    repeats: bool = false,
    /// Its key moves the selection or changes the text: the view follows.
    moves: bool = false,
    /// Its key draws a new frame at once.
    redraw: bool = false,
    /// It opens the palette: the focus goes back where it was when it
    /// closes, and what's typed after its key goes to the palette.
    opens_palette: bool = false,
    /// Its key runs while a field other than the text has the keys (the
    /// find bar, the palette, project search: `FindBar.runsInFields`).
    in_fields: bool = false,
    /// Its key runs over the terminal (`input.terminalPasses`).
    over_terminal: bool = false,
    /// It acts on the text: nothing while no text shows (`input.editsText`).
    edits_text: bool = false,
    /// Whether the palette, the menus and the activity bar offer it now
    /// (#514: the composer's while one is on); null: always. Its key and
    /// `run` work either way.
    shown: ?*const fn (v: *const View) bool = null,
};

/// The keys moved back to the text after an agent's toggle or focus.
pub fn keepKeys(v: *View) void {
    // An editor group made or moved to by an agent doesn't take the keys.
    v.group_focus = false;
    v.problems.focus_list = false;
    v.problems.give_back = false;
    v.explorer.focus_list = false;
    if (v.explorer.naming) |*n| n.focus = false;
    if (v.composer) |c| {
        c.focus_input = false;
        c.focus_on_open = false;
    }
}

/// No arguments; runs `f(v)`. An agent's leaves the keys where they are.
pub fn simple(comptime f: anytype) Run {
    return struct {
        fn run(v: *View, c: Call) Error!?[]const u8 {
            if (c.args.count() != 0) return error.BadArguments;
            try f(v);
            if (c.author != Buffer.local) keepKeys(v);
            return null;
        }
    }.run;
}

/// No arguments; runs `f(v, author)`: its edit or question the asker's.
pub fn asAuthor(comptime f: anytype) Run {
    return struct {
        fn run(v: *View, c: Call) Error!?[]const u8 {
            if (c.args.count() != 0) return error.BadArguments;
            try f(v, c.author);
            return null;
        }
    }.run;
}

/// Spec `name` in `list`, at compile time.
pub fn find(comptime list: []const Spec, comptime name: []const u8) Spec {
    for (list) |s| if (std.mem.eql(u8, s.name, name)) return s;
    @compileError("no command " ++ name);
}

/// The JSON Schema of an arguments struct `T`.
pub fn schema(comptime T: type) []const u8 {
    return switch (@typeInfo(T)) {
        .bool => "{\"type\":\"boolean\"}",
        // Optional: left out (its default null); null itself isn't asked for.
        .optional => |o| schema(o.child),
        .int => |i| if (i.signedness == .unsigned) "{\"type\":\"integer\",\"minimum\":0}" else "{\"type\":\"integer\"}",
        .@"enum" => "{\"enum\":" ++ enumList(std.meta.fieldNames(T)) ++ "}",
        .pointer => |p| if (T == []const u8) "{\"type\":\"string\"}" else if (p.size == .slice) "{\"type\":\"array\",\"items\":" ++ schema(p.child) ++ "}" else @compileError("no schema for " ++ @typeName(T)),
        .@"struct" => |s| blk: {
            var props: []const u8 = "";
            var required: []const u8 = "";
            for (s.field_names, s.field_types, s.field_attrs) |name, FT, attrs| {
                props = props ++ (if (props.len > 0) "," else "") ++ "\"" ++ name ++ "\":" ++ schema(FT);
                if (attrs.default_value_ptr == null) required = required ++ (if (required.len > 0) "," else "") ++ "\"" ++ name ++ "\"";
            }
            break :blk "{\"type\":\"object\",\"properties\":{" ++ props ++ "}," ++
                (if (required.len > 0) "\"required\":[" ++ required ++ "]," else "") ++
                "\"additionalProperties\":false}";
        },
        else => @compileError("no schema for " ++ @typeName(T)),
    };
}

pub fn enumList(comptime names: []const []const u8) []const u8 {
    var out: []const u8 = "[";
    for (names, 0..) |n, i| out = out ++ (if (i > 0) "," else "") ++ "\"" ++ n ++ "\"";
    return out ++ "]";
}
