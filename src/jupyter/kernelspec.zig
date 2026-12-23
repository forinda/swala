// SPDX-License-Identifier: MIT

//! Kernelspecs (#321): the kernels installed, as Jupyter finds them. A
//! kernel is a folder `kernels/<name>/` under one of Jupyter's data
//! folders, holding `kernel.json`: the program to run (`argv`, with
//! `{connection_file}` and `{resource_dir}` filled in at launch), its
//! `display_name`, `language`, `interrupt_mode` and `env`.
//! https://jupyter-client.readthedocs.io/en/stable/kernels.html#kernel-specs
//! https://docs.jupyter.org/en/latest/use/jupyter-directories.html
//!
//! The data folders, first wins for a name: `$JUPYTER_PATH`'s, the
//! user's (`$JUPYTER_DATA_DIR`, else `$XDG_DATA_HOME/jupyter`, else
//! `~/.local/share/jupyter`; `~/Library/Jupyter` on macOS), the active
//! virtual or conda environment's `share/jupyter`, then
//! `/usr/local/share/jupyter` and `/usr/share/jupyter`.
//!
//! The files are untrusted: read at most `max_spec` bytes, regular
//! files only, at most `max_kernels` kernels, `max_argv` arguments and
//! `max_env` variables; a spec that doesn't read is left out, said in
//! the log.
// ponytail: `env` values taken as written (Jupyter expands `${VAR}`
// in them); expand when a kernel needs it. The user's folder comes
// before an environment's, as jupyter_core does outside environments
// (`JUPYTER_PREFER_ENV_PATH` not read).

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const log = std.log.scoped(.jupyter);

/// Most kernels found, all folders together.
pub const max_kernels = 256;
/// Largest `kernel.json` read.
pub const max_spec = 64 << 10;
/// Most arguments in a spec's `argv`, and most variables in its `env`.
pub const max_argv = 64;
pub const max_env = 64;

/// How a kernel is interrupted: SIGINT, or an `interrupt_request` on
/// its control channel.
pub const Interrupt = enum { signal, message };

pub const Var = struct { name: []const u8, value: []const u8 };

pub const Spec = struct {
    /// The folder's name: `python3`.
    name: []const u8,
    /// The folder (`{resource_dir}`).
    dir: []const u8,
    display_name: []const u8,
    language: []const u8,
    argv: []const []const u8,
    env: []const Var = &.{},
    interrupt: Interrupt = .signal,
};

/// Jupyter's data folders, from the environment `env`, in `arena`.
pub fn dataDirs(arena: std.mem.Allocator, env: *const std.process.Environ.Map) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (env.get("JUPYTER_PATH")) |list| {
        var it = std.mem.splitScalar(u8, list, ':');
        while (it.next()) |d| try add(arena, &out, d);
    }
    if (try userDir(arena, env)) |d| try add(arena, &out, d);
    for ([_][]const u8{ "VIRTUAL_ENV", "CONDA_PREFIX" }) |name| if (env.get(name)) |prefix| {
        if (std.fs.path.isAbsolute(prefix)) try add(arena, &out, try std.fmt.allocPrint(arena, "{s}/share/jupyter", .{prefix}));
    };
    try add(arena, &out, "/usr/local/share/jupyter");
    try add(arena, &out, "/usr/share/jupyter");
    return out.items;
}

/// The user's data folder, or null without one.
fn userDir(arena: std.mem.Allocator, env: *const std.process.Environ.Map) error{OutOfMemory}!?[]const u8 {
    if (env.get("JUPYTER_DATA_DIR")) |d| return d;
    const home = env.get("HOME");
    if (builtin.os.tag == .macos) return if (home) |h| try std.fmt.allocPrint(arena, "{s}/Library/Jupyter", .{h}) else null;
    if (env.get("XDG_DATA_HOME")) |x| if (std.fs.path.isAbsolute(x)) return try std.fmt.allocPrint(arena, "{s}/jupyter", .{x});
    return if (home) |h| try std.fmt.allocPrint(arena, "{s}/.local/share/jupyter", .{h}) else null;
}

/// `dir` added when absolute and not there already.
fn add(arena: std.mem.Allocator, out: *std.ArrayList([]const u8), dir: []const u8) error{OutOfMemory}!void {
    if (!std.fs.path.isAbsolute(dir)) return;
    for (out.items) |d| if (std.mem.eql(u8, d, dir)) return;
    try out.append(arena, dir);
}

/// `text` (a kernel.json) as a spec named `name` in `dir`, in `arena`;
/// null when it isn't one (said in the log).
pub fn parse(arena: std.mem.Allocator, name: []const u8, dir: []const u8, text: []const u8) error{OutOfMemory}!?Spec {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{ .duplicate_field_behavior = .use_last }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return refuse(dir, "not JSON"),
    };
    if (v != .object) return refuse(dir, "not an object");
    const args = v.object.get("argv") orelse return refuse(dir, "no argv");
    if (args != .array or args.array.items.len == 0) return refuse(dir, "argv isn't a list of arguments");
    if (args.array.items.len > max_argv) return refuse(dir, "too many arguments");
    const list = try arena.alloc([]const u8, args.array.items.len);
    for (args.array.items, list) |x, *l| {
        if (x != .string or std.mem.indexOfScalar(u8, x.string, 0) != null) return refuse(dir, "an argument isn't text");
        l.* = x.string;
    }
    if (list[0].len == 0) return refuse(dir, "no program");
    var env: std.ArrayList(Var) = .empty;
    if (v.object.get("env")) |e| if (e == .object) {
        var it = e.object.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.* != .string) continue;
            if (env.items.len == max_env) break;
            try env.append(arena, .{ .name = kv.key_ptr.*, .value = kv.value_ptr.string });
        }
    };
    const interrupt: Interrupt = if (str(v, "interrupt_mode")) |m| (if (std.mem.eql(u8, m, "message")) .message else .signal) else .signal;
    return .{
        .name = name,
        .dir = dir,
        .display_name = str(v, "display_name") orelse name,
        .language = str(v, "language") orelse "",
        .argv = list,
        .env = env.items,
        .interrupt = interrupt,
    };
}

fn refuse(dir: []const u8, why: []const u8) ?Spec {
    log.warn("{s}/kernel.json: {s}; kernel left out", .{ dir, why });
    return null;
}

fn str(v: std.json.Value, key: []const u8) ?[]const u8 {
    const x = v.object.get(key) orelse return null;
    return if (x == .string) x.string else null;
}

/// Whether `name` is a kernel's name as Jupyter takes them: letters,
/// digits, `.`, `_`, `-`.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name[0] == '.') return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-') return false;
    return true;
}

/// The kernels in `dirs` (each a data folder), sorted by name, the
/// first folder's winning a name; in `arena`.
pub fn discover(arena: std.mem.Allocator, io: Io, dirs: []const []const u8) error{OutOfMemory}![]Spec {
    var found: std.ArrayList(Spec) = .empty;
    outer: for (dirs) |data| {
        const root = try std.fmt.allocPrint(arena, "{s}/kernels", .{data});
        var dir = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch |e| {
            if (e != error.FileNotFound and e != error.NotDir) log.info("{s}: {t}; no kernels from there", .{ root, e });
            continue;
        };
        defer dir.close(io);
        var entries = dir.iterate();
        while (entries.next(io) catch |e| {
            log.info("{s}: {t}; the rest of its kernels left out", .{ root, e });
            continue :outer;
        }) |e| {
            if (e.kind != .directory or !validName(e.name)) continue;
            const taken = for (found.items) |f| {
                if (std.mem.eql(u8, f.name, e.name)) break true;
            } else false;
            if (taken) continue;
            if (found.items.len == max_kernels) {
                log.warn("over {d} kernels; the rest left out", .{max_kernels});
                break :outer;
            }
            const name = try arena.dupe(u8, e.name);
            const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ root, name });
            var name_buf: [std.fs.max_path_bytes]u8 = undefined;
            const file = std.fmt.bufPrint(&name_buf, "{s}/kernel.json", .{name}) catch continue;
            // A regular file only: opening a FIFO would wait for a writer.
            const st = dir.statFile(io, file, .{}) catch continue;
            if (st.kind != .file) {
                log.warn("{s}/kernel.json: not a regular file; kernel left out", .{path});
                continue;
            }
            const text = dir.readFileAlloc(io, file, arena, .limited(max_spec)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    log.warn("{s}/kernel.json: {t}; kernel left out", .{ path, err });
                    continue;
                },
            };
            if (try parse(arena, name, path, text)) |spec| try found.append(arena, spec);
        }
    }
    std.mem.sort(Spec, found.items, {}, struct {
        fn less(_: void, x: Spec, y: Spec) bool {
            return std.mem.order(u8, x.name, y.name) == .lt;
        }
    }.less);
    return found.items;
}

/// The first of `specs` for `language` (any case), or null.
pub fn forLanguage(specs: []const Spec, language: []const u8) ?*const Spec {
    for (specs) |*s| if (std.ascii.eqlIgnoreCase(s.language, language)) return s;
    return null;
}

/// `spec`'s argv with `{connection_file}` and `{resource_dir}` filled
/// in, in `arena`.
pub fn argv(arena: std.mem.Allocator, spec: *const Spec, connection_file: []const u8) error{OutOfMemory}![]const []const u8 {
    const out = try arena.alloc([]const u8, spec.argv.len);
    for (spec.argv, out) |a, *o| {
        const one = try std.mem.replaceOwned(u8, arena, a, "{connection_file}", connection_file);
        o.* = try std.mem.replaceOwned(u8, arena, one, "{resource_dir}", spec.dir);
    }
    return out;
}

// --- tests

const testing = std.testing;

const python3 =
    \\{
    \\ "argv": ["python3", "-m", "ipykernel_launcher", "-f", "{connection_file}"],
    \\ "display_name": "Python 3 (ipykernel)",
    \\ "language": "python",
    \\ "metadata": {"debugger": true}
    \\}
;

test "kernelspec (#321): the data folders in Jupyter's order, relative and empty ones left out, each once" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    try env.put("JUPYTER_PATH", "/opt/j1::rel/j2:/opt/j3");
    try env.put("HOME", "/home/u");
    try env.put("XDG_DATA_HOME", "/home/u/.data");
    try env.put("VIRTUAL_ENV", "/home/u/venv");
    try env.put("CONDA_PREFIX", "/opt/j1/..");
    const dirs = try dataDirs(a, &env);
    const want = [_][]const u8{
        "/opt/j1",
        "/opt/j3",
        if (builtin.os.tag == .macos) "/home/u/Library/Jupyter" else "/home/u/.data/jupyter",
        "/home/u/venv/share/jupyter",
        "/opt/j1/../share/jupyter",
        "/usr/local/share/jupyter",
        "/usr/share/jupyter",
    };
    try testing.expectEqual(want.len, dirs.len);
    for (want, dirs) |w, d| try testing.expectEqualStrings(w, d);
    // JUPYTER_DATA_DIR over the rest; no HOME: none of the user's.
    var only: std.process.Environ.Map = .init(a);
    try only.put("JUPYTER_DATA_DIR", "/data/jupyter");
    try only.put("JUPYTER_PATH", "/usr/share/jupyter");
    const d2 = try dataDirs(a, &only);
    try testing.expectEqual(3, d2.len);
    try testing.expectEqualStrings("/usr/share/jupyter", d2[0]);
    try testing.expectEqualStrings("/data/jupyter", d2[1]);
    try testing.expectEqualStrings("/usr/local/share/jupyter", d2[2]);
}

test "kernelspec (#321): kernel.json read: argv, names, language, interrupt mode, env; broken ones refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err; // refusals are logged
    const s = (try parse(a, "python3", "/k/python3", python3)).?;
    try testing.expectEqualStrings("python3", s.name);
    try testing.expectEqualStrings("Python 3 (ipykernel)", s.display_name);
    try testing.expectEqualStrings("python", s.language);
    try testing.expectEqual(5, s.argv.len);
    try testing.expectEqual(.signal, s.interrupt);
    const ir = (try parse(a, "ir", "/k/ir", "{\"argv\":[\"R\"],\"language\":\"R\",\"interrupt_mode\":\"message\",\"env\":{\"A\":\"1\",\"B\":2,\"C\":\"\"}}")).?;
    try testing.expectEqual(.message, ir.interrupt);
    try testing.expectEqualStrings("ir", ir.display_name); // none given: its name
    try testing.expectEqual(2, ir.env.len); // B isn't a string
    try testing.expectEqualStrings("A", ir.env[0].name);
    // An unknown interrupt mode: signal, as Jupyter takes it.
    try testing.expectEqual(.signal, (try parse(a, "x", "/k/x", "{\"argv\":[\"x\"],\"interrupt_mode\":\"poke\"}")).?.interrupt);
    var many: std.ArrayList(u8) = .empty;
    try many.appendSlice(a, "{\"argv\":[");
    for (0..max_argv + 1) |i| try many.appendSlice(a, if (i == 0) "\"a\"" else ",\"a\"");
    try many.appendSlice(a, "]}");
    for ([_][]const u8{
        "not json",
        "[]",
        "{}",
        "{\"argv\":[]}",
        "{\"argv\":[\"\"]}",
        "{\"argv\":\"python3\"}",
        "{\"argv\":[\"python3\", 3]}",
        "{\"argv\":[\"a\\u0000b\"]}",
        many.items,
    }) |text| try testing.expectEqual(null, try parse(a, "k", "/k/k", text));
    try testing.expect(validName("python3") and validName("Julia-1.10") and validName("my_kernel.v2"));
    try testing.expect(!validName("") and !validName("a b") and !validName("..") and !validName(".hidden") and !validName("a/b"));
}

test "kernelspec (#321): discovered across folders, sorted, the first folder's winning a name; what doesn't read left out" {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const write = struct {
        fn f(d: Io.Dir, path: []const u8, text: []const u8) !void {
            try d.createDirPath(testing.io, std.fs.path.dirname(path).?);
            try d.writeFile(testing.io, .{ .sub_path = path, .data = text });
        }
    }.f;
    try write(tmp.dir, "one/kernels/python3/kernel.json", python3);
    try write(tmp.dir, "one/kernels/zz/kernel.json", "{\"argv\":[\"zz\"],\"language\":\"Zig\"}");
    try write(tmp.dir, "one/kernels/broken/kernel.json", "{");
    try write(tmp.dir, "one/kernels/bad name/kernel.json", python3);
    try write(tmp.dir, "one/kernels/.hidden/kernel.json", python3);
    try write(tmp.dir, "one/kernels/empty/README", "no kernel.json");
    try write(tmp.dir, "one/kernels/a-file", "");
    try write(tmp.dir, "two/kernels/python3/kernel.json", "{\"argv\":[\"other\"],\"language\":\"python\"}");
    try write(tmp.dir, "two/kernels/ir/kernel.json", "{\"argv\":[\"R\"],\"language\":\"R\"}");
    // A kernel.json too big to be one.
    const big = try a.alloc(u8, max_spec + 1);
    @memset(big, ' ');
    try write(tmp.dir, "two/kernels/huge/kernel.json", big);
    // A kernel.json that's a folder.
    try tmp.dir.createDirPath(io, "two/kernels/dir/kernel.json");
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const dirs = [_][]const u8{
        try std.fmt.allocPrint(a, "{s}/one", .{root}),
        try std.fmt.allocPrint(a, "{s}/missing", .{root}),
        try std.fmt.allocPrint(a, "{s}/two", .{root}),
    };
    const specs = try discover(a, io, &dirs);
    try testing.expectEqual(3, specs.len);
    try testing.expectEqualStrings("ir", specs[0].name);
    try testing.expectEqualStrings("python3", specs[1].name);
    try testing.expectEqualStrings("python3", specs[1].argv[0]); // one's, not two's
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}/python3", .{try std.fmt.allocPrint(a, "{s}/kernels", .{dirs[0]})}), specs[1].dir);
    try testing.expectEqualStrings("zz", specs[2].name);
    try testing.expectEqualStrings("zz", forLanguage(specs, "zig").?.name);
    try testing.expectEqualStrings("python3", forLanguage(specs, "Python").?.name);
    try testing.expectEqual(null, forLanguage(specs, "julia"));
    // {connection_file} and {resource_dir} filled, anywhere in an argument.
    const s: Spec = .{ .name = "k", .dir = "/res", .display_name = "k", .language = "x", .argv = &.{ "run", "-f", "{connection_file}", "--res={resource_dir}/x", "{nothing}" } };
    const filled = try argv(a, &s, "/run/k-1.json");
    try testing.expectEqualStrings("/run/k-1.json", filled[2]);
    try testing.expectEqualStrings("--res=/res/x", filled[3]);
    try testing.expectEqualStrings("{nothing}", filled[4]);
}
