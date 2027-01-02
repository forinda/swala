// SPDX-License-Identifier: MIT

//! `swala --remote` (#265): a running swala takes commands from other
//! programs (scripts, agents, a terminal), the way `nvim --remote` and
//! `code -r` do. JSON-RPC 2.0 (https://www.jsonrpc.org/specification)
//! over a Unix socket, one request or reply per line, at `$SWALA_SOCKET`
//! or `$XDG_RUNTIME_DIR/swala.sock`: the runtime directory is the user's
//! alone (mode 0700, the XDG Base Directory spec), so only they can
//! connect. On Windows (#673) it's `%LOCALAPPDATA%\\swala\\swala.sock`
//! (AF_UNIX, Windows 10 1803 and later), its DACL the user's alone. The
//! first swala to start serves it.
//!
//! Methods:
//!
//! - `list_commands` → `[{"name", "description", "args"}]`, `args` a
//!   JSON Schema of the command's arguments (`commands.zig`).
//! - `run_command {name, args?, author?}`: runs it as `author` (a
//!   number; the local user, 0, by default) → `null`, or an error with
//!   a message.
//! - `info` (#317) → `[{"key", "label", "value"}]`: the running swala's
//!   rows of `swala --info` (memory, files open, font, theme, servers,
//!   plugins, settings, folder); `[]` from a handler without them.
//! - `open {paths}` (#427): each absolute path shown in a tab, as a
//!   launch would → `{"serials": [...]}`, each opening's serial; or an
//!   error naming the file that wasn't opened. `swala --wait`'s.
//! - `waiting {serials}` (#427) → how many of them still have a tab.
//!
//! What clients send is untrusted: bad JSON, params and methods get
//! JSON-RPC errors; a line over `max_line` closes the connection.
// ponytail: one client at a time, on one thread: remote calls are short.
// A client that connects and sends nothing holds up the next ones (not
// swala's window); a timeout if that shows.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const net = Io.net;
const Buffer = @import("Buffer.zig");

const log = std.log.scoped(.swala);

/// Longest request line.
pub const max_line = 1 << 20;

/// What the server does with requests (run on its thread: the handler
/// takes care of reaching the editor safely).
pub const Handler = struct {
    ctx: *anyopaque,
    /// The `list_commands` result, as JSON.
    list: []const u8,
    /// Runs a command: its result, or what went wrong.
    run: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, author: Buffer.Author, name: []const u8, args: ?std.json.Value) Reply,
    /// The `info` result, as JSON (in `arena`); null: `[]`.
    info: ?*const fn (ctx: *anyopaque, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 = null,
    /// `open` (#427): each of `paths` opened in a tab, its file's serial
    /// put in `serials` (as many); null, or why one couldn't be opened.
    open: ?*const fn (ctx: *anyopaque, arena: std.mem.Allocator, paths: []const []const u8, serials: []u64) ?[]const u8 = null,
    /// `waiting` (#427): how many of `serials` are still open.
    waiting: ?*const fn (ctx: *anyopaque, serials: []const u64) usize = null,
};

/// Most files one `open` takes, and serials one `waiting` asks after.
pub const max_wait = 64;

/// What running a command came to.
pub const Reply = union(enum) {
    /// It ran: its result as JSON (in the request's arena), null for none.
    result: ?[]const u8,
    /// It didn't: why, for people.
    failure: []const u8,
};

/// The socket's path: `$SWALA_SOCKET`, else swala.sock in
/// `$XDG_RUNTIME_DIR`; null without either.
pub fn socketPath(buf: []u8, swala_socket: ?[]const u8, runtime_dir: ?[]const u8) ?[]const u8 {
    if (swala_socket) |p| if (p.len > 0) return p;
    const dir = runtime_dir orelse return null;
    if (dir.len == 0) return null;
    return std.fmt.bufPrint(buf, "{s}/swala.sock", .{dir}) catch null;
}

/// Where `Server.start` serves: Linux and Windows (#673).
const served = builtin.os.tag == .linux or builtin.os.tag == .windows;

/// The socket's path from the environment: `$SWALA_SOCKET`, else
/// swala.sock in `$XDG_RUNTIME_DIR`; on Windows in `%LOCALAPPDATA%\\swala`.
pub fn socketPathIn(buf: []u8, env: *const std.process.Environ.Map) ?[]const u8 {
    if (builtin.os.tag != .windows) return socketPath(buf, env.get("SWALA_SOCKET"), env.get("XDG_RUNTIME_DIR"));
    if (env.get("SWALA_SOCKET")) |p| if (p.len > 0) return p;
    const local = env.get("LOCALAPPDATA") orelse return null;
    if (local.len == 0) return null;
    return std.fmt.bufPrint(buf, "{s}\\swala\\swala.sock", .{local}) catch null;
}

/// What's at a socket's path: nothing, a socket, or anything else.
const There = enum { nothing, socket, other };

fn there(io: Io, path: []const u8) There {
    if (builtin.os.tag == .windows) {
        // A socket is a reparse point std's stat can't follow: its tag
        // says whether it's one (an unknown kind could be OneDrive's).
        _ = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return .nothing;
        return if (win.isSocket(path)) .socket else .other;
    }
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return .nothing;
    return if (st.kind == .unix_domain_socket) .socket else .other;
}

/// The socket file's identity for `stop` (stat that works on Windows').
fn inodeOf(io: Io, path: []const u8) ?Io.File.INode {
    const st = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = builtin.os.tag != .windows }) catch return null;
    return st.inode;
}

/// Windows' side (#673): what tells a socket, and the socket made the
/// user's alone. std's sockets there are AFD's, not Winsock's, so the
/// peer's process can't be asked for (SIO_AF_UNIX_GETPEERPID): who may
/// connect is the file's DACL, connecting needing write access to it.
pub const win = struct {
    const w = std.os.windows;
    const HANDLE = w.HANDLE;
    const AclSize = extern struct { count: u32, used: u32, free: u32 };
    extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, sa: ?*anyopaque, disposition: u32, flags: u32, template: ?HANDLE) callconv(.winapi) HANDLE;
    extern "kernel32" fn GetFileInformationByHandleEx(h: HANDLE, class: c_int, info: *anyopaque, len: u32) callconv(.winapi) c_int;
    extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;
    extern "kernel32" fn GetFullPathNameW(name: [*:0]const u16, len: u32, buf: [*]u16, file: ?*?[*:0]u16) callconv(.winapi) u32;
    extern "kernel32" fn GetFileAttributesW(name: [*:0]const u16) callconv(.winapi) u32;
    extern "kernel32" fn GetFinalPathNameByHandleW(h: HANDLE, buf: [*]u16, len: u32, flags: u32) callconv(.winapi) u32;
    extern "advapi32" fn OpenProcessToken(process: HANDLE, access: u32, token: *HANDLE) callconv(.winapi) c_int;
    extern "advapi32" fn GetTokenInformation(token: HANDLE, class: c_int, info: ?*anyopaque, len: u32, returned: *u32) callconv(.winapi) c_int;
    extern "advapi32" fn GetLengthSid(sid: *anyopaque) callconv(.winapi) u32;
    extern "advapi32" fn EqualSid(a: *anyopaque, b: *anyopaque) callconv(.winapi) c_int;
    extern "advapi32" fn InitializeAcl(acl: *anyopaque, len: u32, revision: u32) callconv(.winapi) c_int;
    extern "advapi32" fn AddAccessAllowedAce(acl: *anyopaque, revision: u32, mask: u32, sid: *anyopaque) callconv(.winapi) c_int;
    extern "advapi32" fn SetSecurityInfo(h: HANDLE, kind: c_int, info: u32, owner: ?*anyopaque, group: ?*anyopaque, dacl: ?*anyopaque, sacl: ?*anyopaque) callconv(.winapi) u32;
    extern "advapi32" fn GetSecurityInfo(h: HANDLE, kind: c_int, info: u32, owner: ?*?*anyopaque, group: ?*anyopaque, dacl: *?*anyopaque, sacl: ?*anyopaque, sd: *?*anyopaque) callconv(.winapi) u32;
    extern "advapi32" fn GetAclInformation(acl: *anyopaque, info: *AclSize, len: u32, class: c_int) callconv(.winapi) c_int;
    extern "advapi32" fn GetAce(acl: *anyopaque, index: u32, ace: **anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn LocalFree(mem: ?*anyopaque) callconv(.winapi) ?*anyopaque;
    extern "advapi32" fn CreateWellKnownSid(kind: c_int, domain: ?*anyopaque, sid: *anyopaque, len: *u32) callconv(.winapi) c_int;

    const read_control = 0x00020000;
    const write_dac = 0x00040000;
    const read_attributes = 0x80;
    const list_directory = 0x1;
    const open_reparse_point = 0x00200000;
    const backup_semantics = 0x02000000;
    const file_object = 1; // SE_FILE_OBJECT
    const owner_info = 0x1;
    const dacl_info = 0x4;
    const protected_dacl = 0x80000000; // not inherited from the folder
    const af_unix_tag = 0x80000023; // IO_REPARSE_TAG_AF_UNIX

    /// The file at `path` itself (not what a link names), or null.
    fn open(path: []const u8, access: u32) ?HANDLE {
        return openWith(path, access, open_reparse_point | backup_semantics);
    }

    fn openWith(path: []const u8, access: u32, flags: u32) ?HANDLE {
        var wide: [std.fs.max_path_bytes:0]u16 = undefined;
        const n = std.unicode.wtf8ToWtf16Le(&wide, path) catch return null;
        if (n >= wide.len) return null;
        wide[n] = 0;
        const h = CreateFileW(&wide, access, 7, null, 3, flags, null);
        return if (h == w.INVALID_HANDLE_VALUE) null else h;
    }

    fn isSocket(path: []const u8) bool {
        const h = open(path, read_attributes) orelse return false;
        defer w.CloseHandle(h);
        var info: extern struct { attributes: u32, tag: u32 } = undefined;
        if (GetFileInformationByHandleEx(h, 9, &info, @sizeOf(@TypeOf(info))) == 0) return false; // FileAttributeTagInfo
        return info.attributes & 0x400 != 0 and info.tag == af_unix_tag; // FILE_ATTRIBUTE_REPARSE_POINT
    }

    /// The process's user's SID, in `buf`.
    fn user(buf: *align(8) [256]u8) ?*anyopaque {
        var token: HANDLE = undefined;
        if (OpenProcessToken(GetCurrentProcess(), 0x0008, &token) == 0) return null; // TOKEN_QUERY
        defer w.CloseHandle(token);
        var n: u32 = 0;
        if (GetTokenInformation(token, 1, buf, buf.len, &n) == 0) return null; // TokenUser
        return @as(*const *anyopaque, @ptrCast(buf)).*;
    }

    /// The socket's DACL replaced by one entry: the user, all access.
    pub fn makePrivate(path: []const u8) bool {
        var sid_buf: [256]u8 align(8) = undefined;
        const sid = user(&sid_buf) orelse return false;
        var acl: [256]u8 align(8) = undefined;
        const len = 8 + 8 + GetLengthSid(sid); // ACL, ACCESS_ALLOWED_ACE less its SidStart, the SID
        if (len > acl.len) return false;
        if (InitializeAcl(&acl, len, 2) == 0 or AddAccessAllowedAce(&acl, 2, 0x1F01FF, sid) == 0) return false; // FILE_ALL_ACCESS
        const h = open(path, write_dac | read_control) orelse return false;
        defer w.CloseHandle(h);
        return SetSecurityInfo(h, file_object, dacl_info | protected_dacl, null, null, &acl, null) == 0;
    }

    /// Whether this process runs elevated (an administrator's full
    /// token): then the user's other programs, unelevated, mustn't
    /// drive it, or `--remote` would get round UAC.
    fn elevated() bool {
        var token: HANDLE = undefined;
        if (OpenProcessToken(GetCurrentProcess(), 0x0008, &token) == 0) return true; // TOKEN_QUERY
        defer w.CloseHandle(token);
        var is: u32 = 0;
        var n: u32 = 0;
        if (GetTokenInformation(token, 20, &is, 4, &n) == 0) return true; // TokenElevation
        return is != 0;
    }

    /// Whether only the user, SYSTEM and Administrators may reach into
    /// the folder `dir`: what a socket made there has until its own
    /// DACL is set (std listens as it binds), so no one else can connect
    /// meanwhile. An entry only for what's made inside it (inherit-only)
    /// or one denying access doesn't count.
    pub fn holdPrivate(dir: []const u8) ?HANDLE {
        var sid_buf: [256]u8 align(8) = undefined;
        const me = user(&sid_buf) orelse return null;
        var system: [68]u8 align(8) = undefined;
        var admins: [68]u8 align(8) = undefined;
        var len: u32 = system.len;
        if (CreateWellKnownSid(22, null, &system, &len) == 0) return null; // WinLocalSystemSid
        len = admins.len;
        if (CreateWellKnownSid(26, null, &admins, &len) == 0) return null; // WinBuiltinAdministratorsSid
        var owner: [68]u8 align(8) = undefined;
        len = owner.len;
        if (CreateWellKnownSid(3, null, &owner, &len) == 0) return null; // WinCreatorOwnerSid
        // Not followed: a junction or link is refused, never checked as
        // where it leads now. Shared for reading and writing but not
        // deleting, so it can't be renamed away while held.
        var wide: [std.fs.max_path_bytes:0]u16 = undefined;
        const n = std.unicode.wtf8ToWtf16Le(&wide, dir) catch return null;
        if (n >= wide.len) return null;
        wide[n] = 0;
        // FILE_LIST_DIRECTORY too: the sharing is checked only against
        // handles with a data right, so without it a rename goes through.
        const h = CreateFileW(&wide, read_control | read_attributes | list_directory, 3, null, 3, open_reparse_point | backup_semantics, null);
        if (h == w.INVALID_HANDLE_VALUE) return null;
        var keep = false;
        defer if (!keep) w.CloseHandle(h);
        // Its folders above checked once it's held: none of them can be
        // renamed away, or a junction put in its place, from then on.
        if (!plainAncestors(&wide)) return null;
        var info: extern struct { attributes: u32, tag: u32 } = undefined;
        if (GetFileInformationByHandleEx(h, 9, &info, @sizeOf(@TypeOf(info))) == 0) return null; // FileAttributeTagInfo
        if (info.attributes & 0x400 != 0 or info.attributes & 0x10 == 0) return null; // a reparse point, or not a folder
        var owner_sid: ?*anyopaque = null;
        var dacl: ?*anyopaque = null;
        var sd: ?*anyopaque = null;
        if (GetSecurityInfo(h, file_object, owner_info | dacl_info, &owner_sid, null, &dacl, null, &sd) != 0) return null;
        defer _ = LocalFree(sd);
        // Its owner can rewrite its DACL.
        const o = owner_sid orelse return null;
        if (EqualSid(o, me) == 0 and EqualSid(o, &system) == 0 and EqualSid(o, &admins) == 0) return null;
        const acl = dacl orelse return null; // no DACL: everyone
        var size: AclSize = undefined;
        if (GetAclInformation(acl, &size, @sizeOf(AclSize), 2) == 0) return null;
        for (0..size.count) |i| {
            var ace: *anyopaque = undefined;
            if (GetAce(acl, @intCast(i), &ace) == 0) return null;
            const bytes: [*]u8 = @ptrCast(ace);
            switch (bytes[0]) {
                0, 9 => {}, // ACCESS_ALLOWED_ACE_TYPE, ACCESS_ALLOWED_CALLBACK_ACE_TYPE
                1, 6, 10, 12 => continue, // denies only take access away
                else => return null, // an allow of another shape: not read, not trusted
            }
            const inherit_only = bytes[1] & 0x08 != 0;
            // An inherit-only entry that objects don't inherit (OBJECT_INHERIT_ACE)
            // never reaches the socket.
            if (inherit_only and bytes[1] & 0x01 == 0) continue;
            const sid = bytes + 8;
            if (EqualSid(sid, me) != 0 or EqualSid(sid, &system) != 0 or EqualSid(sid, &admins) != 0) continue;
            // CREATOR OWNER becomes whoever makes the file: this user.
            if (inherit_only and EqualSid(sid, &owner) != 0) continue;
            return null;
        }
        keep = true;
        return h;
    }

    /// `name` in the folder `held` by its final path (`X:\\…`, no
    /// junction on it), in `buf`; null for a share's or one too long.
    fn socketIn(held: HANDLE, name: []const u8, buf: []u8) ?[]const u8 {
        var wide: [std.fs.max_path_bytes:0]u16 = undefined;
        const n = GetFinalPathNameByHandleW(held, &wide, wide.len, 0); // FILE_NAME_NORMALIZED, VOLUME_NAME_DOS
        if (n == 0 or n >= wide.len) return null;
        var full: []const u16 = wide[0..n];
        const long = std.unicode.utf8ToUtf16LeStringLiteral("\\\\?\\");
        if (std.mem.startsWith(u16, full, long)) full = full[long.len..];
        if (full.len < 3 or full[1] != ':' or full[2] != '\\') return null; // a share's (`UNC\\…`)
        if (full.len * 3 > buf.len) return null;
        const k = std.unicode.wtf16LeToWtf8(buf, full);
        const sep: usize = if (buf[k - 1] == '\\') 0 else 1;
        if (k + sep + name.len > buf.len) return null;
        if (sep == 1) buf[k] = '\\';
        @memcpy(buf[k + sep ..][0..name.len], name);
        return buf[0 .. k + sep + name.len];
    }

    /// Whether every folder above `dir` (made absolute) on a drive is a
    /// plain folder, no junction or link: one there could be pointed
    /// elsewhere between the check and the bind, the held folder with
    /// it (#684 review). A share's path, or one not read: false. Called
    /// with `dir` held: a folder holding an open one can't be renamed.
    fn plainAncestors(dir: [*:0]const u16) bool {
        var full: [std.fs.max_path_bytes:0]u16 = undefined;
        const n = GetFullPathNameW(dir, full.len, &full, null);
        if (n == 0 or n >= full.len) return false;
        // `X:\` and what's under it only.
        if (n < 3 or full[1] != ':' or full[2] != '\\') return false;
        var i: usize = 3;
        while (i < n) : (i += 1) {
            if (full[i] != '\\') continue;
            full[i] = 0;
            const a = GetFileAttributesW(@ptrCast(&full));
            full[i] = '\\';
            if (a == 0xFFFF_FFFF or a & 0x400 != 0 or a & 0x10 == 0) return false; // gone, a reparse point, or not a folder
        }
        return true;
    }

    /// Whether the DACL is one entry allowing the user alone (tests).
    pub fn onlyUser(path: []const u8) !bool {
        var sid_buf: [256]u8 align(8) = undefined;
        const sid = user(&sid_buf) orelse return error.NoUser;
        const h = open(path, read_control) orelse return error.CantOpen;
        defer w.CloseHandle(h);
        var dacl: ?*anyopaque = null;
        var sd: ?*anyopaque = null;
        if (GetSecurityInfo(h, file_object, dacl_info, null, null, &dacl, null, &sd) != 0) return error.NoDacl;
        defer _ = LocalFree(sd);
        var size: AclSize = undefined;
        if (GetAclInformation(dacl orelse return false, &size, @sizeOf(AclSize), 2) == 0) return error.NoDacl; // AclSizeInformation
        if (size.count != 1) return false;
        var ace: *anyopaque = undefined;
        if (GetAce(dacl.?, 0, &ace) == 0) return error.NoDacl;
        const bytes: [*]u8 = @ptrCast(ace);
        if (bytes[0] != 0) return false; // ACCESS_ALLOWED_ACE_TYPE
        return EqualSid(bytes + 8, sid) != 0;
    }
};

/// The reply to one request `line` (null for a notification), in `arena`.
pub fn handle(arena: std.mem.Allocator, h: Handler, line: []const u8) error{OutOfMemory}!?[]const u8 {
    const req = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return try failure(arena, .null, -32700, "not JSON"),
    };
    if (req != .object) return try failure(arena, .null, -32600, "not a request object");
    const id: ?std.json.Value = req.object.get("id");
    // Echoed back as is: only what JSON-RPC allows (a nested array would
    // be written back recursively, deeper than std.json's writer takes).
    if (id) |i| switch (i) {
        .null, .integer, .float, .number_string, .string => {},
        else => return try failure(arena, .null, -32600, "id: a string, a number or null"),
    };
    const method = req.object.get("method") orelse return try failure(arena, id orelse .null, -32600, "no method");
    if (method != .string) return try failure(arena, id orelse .null, -32600, "no method");
    const params: ?std.json.Value = req.object.get("params");
    if (std.mem.eql(u8, method.string, "list_commands")) {
        const i = id orelse return null;
        return try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"result\":{s}}}", .{ std.json.fmt(i, .{}), h.list });
    }
    if (std.mem.eql(u8, method.string, "info")) {
        const i = id orelse return null;
        const rows = if (h.info) |f| try f(h.ctx, arena) else "[]";
        return try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"result\":{s}}}", .{ std.json.fmt(i, .{}), rows });
    }
    if (std.mem.eql(u8, method.string, "run_command")) {
        const p = params orelse return try failure(arena, id orelse return null, -32602, "params: {name, args?, author?}");
        if (p != .object) return try failure(arena, id orelse return null, -32602, "params: {name, args?, author?}");
        const name = p.object.get("name") orelse .null;
        if (name != .string) return try failure(arena, id orelse return null, -32602, "params.name: a command's name");
        var author: Buffer.Author = Buffer.local;
        if (p.object.get("author")) |a| {
            if (a != .integer or a.integer < 0 or a.integer > std.math.maxInt(Buffer.Author))
                return try failure(arena, id orelse return null, -32602, "params.author: a whole number from 0");
            author = @intCast(a.integer);
        }
        const result = switch (h.run(h.ctx, arena, author, name.string, p.object.get("args"))) {
            .failure => |message| return try failure(arena, id orelse return null, -32000, message),
            .result => |r| r orelse "null",
        };
        const i = id orelse return null;
        return try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"result\":{s}}}", .{ std.json.fmt(i, .{}), result });
    }
    if (std.mem.eql(u8, method.string, "open") or std.mem.eql(u8, method.string, "waiting")) {
        // A notification is still run (JSON-RPC 2.0 § 4.1), its reply dropped.
        const reply = try waitRequest(arena, h, id orelse .null, method.string, params);
        return if (id == null) null else reply;
    }
    return try failure(arena, id orelse return null, -32601, "no such method (list_commands, run_command, info, open, waiting)");
}

/// `open {paths}` → `{"serials": [...]}`, `waiting {serials}` → how
/// many are still open (#427).
fn waitRequest(arena: std.mem.Allocator, h: Handler, id: std.json.Value, method: []const u8, params: ?std.json.Value) error{OutOfMemory}![]const u8 {
    const opening = std.mem.eql(u8, method, "open");
    const key = if (opening) "paths" else "serials";
    const usage = if (opening) "params: {paths: [absolute paths]}" else "params: {serials: [numbers open returned]}";
    if ((opening and h.open == null) or (!opening and h.waiting == null)) return failure(arena, id, -32601, "this swala doesn't open files for others");
    const p = params orelse return failure(arena, id, -32602, usage);
    if (p != .object) return failure(arena, id, -32602, usage);
    const list = p.object.get(key) orelse return failure(arena, id, -32602, usage);
    if (list != .array or list.array.items.len == 0 or list.array.items.len > max_wait) return failure(arena, id, -32602, usage);
    var serials: [max_wait]u64 = undefined;
    const n = list.array.items.len;
    if (opening) {
        var paths: [max_wait][]const u8 = undefined;
        for (list.array.items, paths[0..n]) |v, *path| {
            if (v != .string or !std.fs.path.isAbsolute(v.string)) return failure(arena, id, -32602, usage);
            path.* = v.string;
        }
        if (h.open.?(h.ctx, arena, paths[0..n], serials[0..n])) |why| return failure(arena, id, -32000, why);
        return std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"result\":{{\"serials\":{f}}}}}", .{ std.json.fmt(id, .{}), std.json.fmt(serials[0..n], .{}) });
    }
    for (list.array.items, serials[0..n]) |v, *serial| {
        if (v != .integer or v.integer < 0) return failure(arena, id, -32602, usage);
        serial.* = @intCast(v.integer);
    }
    return std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"result\":{d}}}", .{ std.json.fmt(id, .{}), h.waiting.?(h.ctx, serials[0..n]) });
}

fn failure(arena: std.mem.Allocator, id: std.json.Value, code: i32, message: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"error\":{{\"code\":{d},\"message\":{f}}}}}", .{
        std.json.fmt(id, .{}), code, std.json.fmt(message, .{}),
    });
}

/// The listening socket and the thread serving it.
/// Whether an elevated swala refuses to serve (Windows). Tests turn
/// this off: CI's runners and sshd's sessions are elevated.
pub var refuse_elevated = true;

pub const Server = struct {
    gpa: std.mem.Allocator,
    io: Io,
    path: []const u8,
    listener: net.Server,
    handler: Handler,
    thread: std.Thread = undefined,
    /// On Windows `serve` runs as an Io task: a shutdown there wakes
    /// neither accept nor a read (see `stop`).
    task: if (builtin.os.tag == .windows) Io.Future(void) else void = undefined,
    quit: std.atomic.Value(bool) = .init(false),
    /// The socket file made, so `stop` removes it only if it's still ours.
    inode: ?Io.File.INode = null,
    /// The connection being served, for `stop` to end.
    client_lock: Io.Mutex = .init,
    client: ?net.Stream = null,

    pub const StartError = error{ OutOfMemory, InUse, Unavailable } || std.Thread.SpawnError;

    /// Listens at `path`, unless a running swala already does (`InUse`).
    /// A socket left by one that's gone is replaced.
    // ponytail: Linux and Windows only (#615, #673): on macOS nothing
    // checks who connects (`fromUs`); getpeereid there is the upgrade.
    pub fn start(gpa: std.mem.Allocator, io: Io, asked: []const u8, handler: Handler) StartError!*Server {
        if (!served) return error.Unavailable;
        if (builtin.os.tag == .windows and refuse_elevated and win.elevated()) {
            log.info("remote: running as administrator; not serving (your other programs would drive it)", .{});
            return error.Unavailable;
        }
        // On Windows its folder, %LOCALAPPDATA%\swala, made when it isn't
        // there (taking %LOCALAPPDATA%'s permissions), and only one others
        // can't reach into, before anything at the path is touched; held
        // until the socket is the user's alone.
        const folder: if (builtin.os.tag == .windows) std.os.windows.HANDLE else void = if (builtin.os.tag == .windows) held: {
            // A bare name is in the working folder (#684 review).
            const d = std.fs.path.dirname(asked) orelse ".";
            Io.Dir.cwd().createDirPath(io, d) catch {};
            break :held win.holdPrivate(d) orelse {
                log.warn("remote: others can reach into {s}; not serving", .{d});
                return error.Unavailable;
            };
        } else {};
        defer if (builtin.os.tag == .windows) std.os.windows.CloseHandle(folder);
        // On Windows the socket made through the held folder's own path,
        // not the one asked: it holds no junction, and the folders on it
        // hold the one held, so none can be renamed away (#684 review).
        var real_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = if (builtin.os.tag == .windows)
            win.socketIn(folder, std.fs.path.basename(asked), &real_buf) orelse {
                log.warn("remote: {s}'s folder can't be named; not serving", .{asked});
                return error.Unavailable;
            }
        else
            asked;
        const address = net.UnixAddress.init(path) catch return error.Unavailable;
        switch (there(io, path)) {
            .nothing => {},
            // Anything at the path that isn't a socket is someone's file:
            // left alone, and never connected to (macOS fails that with
            // ENOTSOCK, which std takes for a bug and panics on in debug
            // builds).
            .other => {
                log.warn("remote: {s} is not a socket; not serving", .{path});
                return error.Unavailable;
            },
            .socket => if (address.connect(io)) |stream| {
                stream.close(io);
                return error.InUse;
            } else |e| switch (e) {
                error.FileNotFound => {},
                // A socket no one listens at: left by a swala that's gone
                // (Windows says Unexpected for a refusal).
                error.ConnectionRefused, error.Unexpected => {
                    if (e == error.Unexpected and builtin.os.tag != .windows) return error.Unavailable;
                    if (there(io, path) != .socket) return error.Unavailable; // replaced meanwhile
                    Io.Dir.cwd().deleteFile(io, path) catch return error.Unavailable;
                },
                else => return error.Unavailable,
            },
        }
        const s = try gpa.create(Server);
        errdefer gpa.destroy(s);
        const owned = try gpa.dupe(u8, path);
        errdefer gpa.free(owned);
        s.* = .{ .gpa = gpa, .io = io, .path = owned, .handler = handler, .listener = address.listen(io, .{}) catch |e| {
            log.warn("remote: can't listen at {s}: {t}", .{ path, e });
            return error.Unavailable;
        } };
        errdefer s.listener.deinit(io);
        // The user's only, whatever the umask; and `serve` turns away
        // peers that aren't the user (`SWALA_SOCKET` may be in /tmp).
        if (builtin.os.tag == .linux) {
            var z: [std.fs.max_path_bytes:0]u8 = undefined;
            @memcpy(z[0..path.len], path);
            z[path.len] = 0;
            if (std.os.linux.errno(std.os.linux.fchmodat(std.os.linux.AT.FDCWD, &z, 0o600)) != .SUCCESS) {
                log.warn("remote: can't make {s} private; not serving", .{path});
                Io.Dir.cwd().deleteFile(io, path) catch {};
                return error.Unavailable;
            }
        }
        if (builtin.os.tag == .windows and !win.makePrivate(path)) {
            log.warn("remote: can't make {s} private; not serving", .{path});
            Io.Dir.cwd().deleteFile(io, path) catch {};
            return error.Unavailable;
        }
        s.inode = inodeOf(io, path);
        if (builtin.os.tag == .windows) {
            s.task = io.concurrent(serve, .{s}) catch return error.Unavailable;
        } else s.thread = try std.Thread.spawn(.{}, serve, .{s});
        return s;
    }

    /// Stops serving (ending the connection being served), removes the
    /// socket and frees `s`.
    pub fn stop(s: *Server) void {
        s.quit.store(true, .release);
        if (builtin.os.tag == .windows) {
            // A cancel that lands in accept with a connection half taken
            // has std print a trace, so accept is woken by a connection of
            // our own; a client being served (a read) is cancelled.
            s.client_lock.lockUncancelable(s.io);
            const serving = s.client != null;
            s.client_lock.unlock(s.io);
            const woke = !serving and wake: {
                // Only to our own socket: anything else there may refuse,
                // which std prints a trace for too.
                const ours = inodeOf(s.io, s.path) orelse break :wake false;
                if (s.inode == null or ours != s.inode.?) break :wake false;
                const address = net.UnixAddress.init(s.path) catch break :wake false;
                const stream = address.connect(s.io) catch break :wake false;
                stream.close(s.io);
                break :wake true;
            };
            if (woke) s.task.await(s.io) else s.task.cancel(s.io);
        } else {
            s.client_lock.lockUncancelable(s.io);
            if (s.client) |c| c.shutdown(s.io, .both) catch {};
            s.client_lock.unlock(s.io);
            // Wakes accept (SocketNotListening), whatever became of the file.
            const listening: net.Stream = .{ .socket = s.listener.socket };
            listening.shutdown(s.io, .both) catch {};
            s.thread.join();
        }
        s.listener.deinit(s.io);
        // Removed or replaced since (another swala's socket): left alone.
        if (inodeOf(s.io, s.path)) |inode| {
            if (s.inode != null and inode == s.inode.?) Io.Dir.cwd().deleteFile(s.io, s.path) catch {};
        }
        s.gpa.free(s.path);
        s.gpa.destroy(s);
    }

    fn serve(s: *Server) void {
        const buf = s.gpa.alloc(u8, max_line) catch {
            log.err("remote: out of memory; not serving", .{});
            return;
        };
        defer s.gpa.free(buf);
        while (!s.quit.load(.acquire)) {
            const stream = s.listener.accept(s.io) catch |e| switch (e) {
                error.SocketNotListening, error.Canceled => return, // `stop`
                else => {
                    // Out of fds or memory: the connection waits in the
                    // backlog; try again in a while, not in a busy loop.
                    log.warn("remote: accept: {t}", .{e});
                    s.io.sleep(.fromMilliseconds(500), .awake) catch return;
                    continue;
                },
            };
            if (!fromUs(stream)) {
                log.warn("remote: a connection from another user; closed", .{});
                stream.close(s.io);
                continue;
            }
            s.client_lock.lockUncancelable(s.io);
            s.client = stream;
            s.client_lock.unlock(s.io);
            if (!s.quit.load(.acquire)) s.serveClient(stream, buf);
            s.client_lock.lockUncancelable(s.io);
            s.client = null;
            stream.close(s.io);
            s.client_lock.unlock(s.io);
        }
    }

    fn serveClient(s: *Server, stream: net.Stream, buf: []u8) void {
        var reader = net.Stream.Reader.init(stream, s.io, buf);
        var out: [4096]u8 = undefined;
        var writer = net.Stream.Writer.init(stream, s.io, &out);
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        while (true) {
            const line = reader.interface.takeDelimiter('\n') catch |e| {
                if (e == error.StreamTooLong) log.info("remote: a line over {d} bytes; closing that connection", .{max_line});
                return;
            } orelse return;
            _ = arena.reset(.retain_capacity);
            const reply = handle(arena.allocator(), s.handler, line) catch return orelse continue;
            writer.interface.writeAll(reply) catch return;
            writer.interface.writeByte('\n') catch return;
            writer.interface.flush() catch return;
        }
    }
};

/// Sends one request to the swala at `path` and returns its reply line
/// (in `gpa`).
pub fn call(gpa: std.mem.Allocator, io: Io, path: []const u8, method: []const u8, params: ?std.json.Value) ![]u8 {
    return request(gpa, io, path, method, params, null);
}

fn request(gpa: std.mem.Allocator, io: Io, path: []const u8, method: []const u8, params: ?std.json.Value, timeout_ms: ?u32) ![]u8 {
    const address = try net.UnixAddress.init(path);
    // Never connect to what isn't a socket (see `Server.start`).
    switch (there(io, path)) {
        .other => return error.NotASocket,
        // Windows answers nothing there, and a refusal, Unexpected.
        .nothing => if (builtin.os.tag == .windows) return error.FileNotFound,
        .socket => {},
    }
    const stream = address.connect(io) catch |e| return if (builtin.os.tag == .windows and e == error.Unexpected) error.ConnectionRefused else e;
    defer stream.close(io);
    var out: [4096]u8 = undefined;
    var writer = net.Stream.Writer.init(stream, io, &out);
    try writer.interface.print("{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":{f}", .{std.json.fmt(method, .{})});
    if (params) |p| try writer.interface.print(",\"params\":{f}", .{std.json.fmt(p, .{})});
    try writer.interface.writeAll("}\n");
    try writer.interface.flush();
    if (timeout_ms) |ms| return if (builtin.os.tag == .linux) lineWithin(gpa, io, stream, ms) else lineWithinTask(gpa, io, stream, ms);
    const buf = try gpa.alloc(u8, 16 << 20);
    defer gpa.free(buf);
    var reader = net.Stream.Reader.init(stream, io, buf);
    const line = (try reader.interface.takeDelimiter('\n')) orelse return error.NoReply;
    return gpa.dupe(u8, line);
}

/// `call`, given up on (`error.Timeout`) when the reply hasn't come
/// within `timeout_ms` of sending: a swala stopped or busy doesn't hold
/// the caller.
pub fn callWithin(gpa: std.mem.Allocator, io: Io, path: []const u8, method: []const u8, params: ?std.json.Value, timeout_ms: u32) anyerror![]u8 {
    return request(gpa, io, path, method, params, timeout_ms);
}

/// The reply line read from `stream` by `poll` and `read`, at most
/// `timeout_ms` after now (a timed-out blocking read would be EAGAIN,
/// which std's reader takes for a bug).
fn lineWithin(gpa: std.mem.Allocator, io: Io, stream: net.Stream, timeout_ms: u32) ![]u8 {
    const posix = std.posix;
    const deadline = Io.Clock.awake.now(io).nanoseconds + @as(i96, timeout_ms) * std.time.ns_per_ms;
    var line: std.ArrayList(u8) = .empty;
    errdefer line.deinit(gpa);
    var buf: [4096]u8 = undefined;
    while (true) {
        const left = deadline - Io.Clock.awake.now(io).nanoseconds;
        if (left <= 0) return error.Timeout;
        var fds = [_]posix.pollfd{.{ .fd = stream.socket.handle, .events = posix.POLL.IN, .revents = 0 }};
        if (try posix.poll(&fds, @intCast(@divTrunc(left + std.time.ns_per_ms - 1, std.time.ns_per_ms))) == 0) return error.Timeout;
        const n = try posix.read(stream.socket.handle, &buf);
        if (n == 0) return error.NoReply;
        if (try appendLine(gpa, &line, buf[0..n], max_reply)) |_| return line.toOwnedSlice(gpa);
    }
}

/// `lineWithin` where there's no `poll` (Windows): the line read as a
/// task of its own, cancelled past `timeout_ms` (Windows' sockets don't
/// wake a read for a shutdown, and std's Io cancels it).
fn lineWithinTask(gpa: std.mem.Allocator, io: Io, stream: net.Stream, timeout_ms: u32) ![]u8 {
    const Read = struct {
        fn run(a: std.mem.Allocator, rio: Io, st: net.Stream, done: *std.atomic.Value(bool)) anyerror![]u8 {
            defer done.store(true, .release);
            var line: std.ArrayList(u8) = .empty;
            errdefer line.deinit(a);
            var buf: [4096]u8 = undefined;
            var reader = net.Stream.Reader.init(st, rio, &buf);
            while (true) {
                const chunk = reader.interface.peekGreedy(1) catch |e| return if (e == error.EndOfStream) error.NoReply else reader.err orelse e;
                const got = try appendLine(a, &line, chunk, max_reply);
                reader.interface.toss(chunk.len);
                if (got != null) return line.toOwnedSlice(a);
            }
        }
    };
    var done: std.atomic.Value(bool) = .init(false);
    var task = try io.concurrent(Read.run, .{ gpa, io, stream, &done });
    const deadline = Io.Clock.awake.now(io).nanoseconds + @as(i96, timeout_ms) * std.time.ns_per_ms;
    while (!done.load(.acquire) and Io.Clock.awake.now(io).nanoseconds < deadline) io.sleep(.fromMilliseconds(5), .awake) catch break;
    if (done.load(.acquire)) return task.await(io);
    if (task.cancel(io)) |late| gpa.free(late) else |_| {}
    return error.Timeout;
}

/// The most bytes of a reply line.
const max_reply = 16 << 20;

/// `chunk` added to the reply `line`, up to its newline: the line when
/// that ends it, null when more is to come; past `max` bytes refused.
fn appendLine(gpa: std.mem.Allocator, line: *std.ArrayList(u8), chunk: []const u8, max: usize) !?[]const u8 {
    if (std.mem.indexOfScalar(u8, chunk, '\n')) |i| {
        if (line.items.len + i > max) return error.StreamTooLong;
        try line.appendSlice(gpa, chunk[0..i]);
        return line.items;
    }
    if (line.items.len + chunk.len > max) return error.StreamTooLong;
    try line.appendSlice(gpa, chunk);
    return null;
}

/// Whether the peer of `stream` runs as this process's user (Linux:
/// SO_PEERCRED). On Windows the socket's DACL is all there is
/// (`win.makePrivate`).
// ponytail: other systems (getpeereid) when swala runs there.
fn fromUs(stream: net.Stream) bool {
    if (builtin.os.tag != .linux) return true;
    const linux = std.os.linux;
    // struct ucred (socket(7)); std doesn't name it.
    const Cred = extern struct { pid: i32, uid: u32, gid: u32 };
    var cred: Cred = undefined;
    var len: linux.socklen_t = @sizeOf(Cred);
    if (linux.errno(linux.getsockopt(stream.socket.handle, linux.SOL.SOCKET, linux.SO.PEERCRED, @ptrCast(&cred), &len)) != .SUCCESS) return false;
    return cred.uid == linux.getuid();
}

const testing = std.testing;

const TestHandler = struct {
    ran: std.ArrayList(u8) = .empty,
    fn run(ctx: *anyopaque, arena: std.mem.Allocator, author: Buffer.Author, name: []const u8, args: ?std.json.Value) Reply {
        const t: *TestHandler = @ptrCast(@alignCast(ctx));
        _ = arena;
        if (std.mem.eql(u8, name, "fail")) return .{ .failure = "it failed" };
        if (std.mem.eql(u8, name, "count")) return .{ .result = "{\"n\":3}" };
        t.ran.print(testing.allocator, "{s} by {d} with {s}", .{ name, author, if (args) |a| @tagName(a) else "nothing" }) catch {};
        return .{ .result = null };
    }
    fn handler(t: *TestHandler) Handler {
        return .{ .ctx = t, .list = "[{\"name\":\"x\"}]", .run = run };
    }
    fn info(ctx: *anyopaque, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        _ = ctx;
        return arena.dupe(u8, "[{\"key\":\"keymap\",\"label\":\"Keymap\",\"value\":\"vscode\"}]");
    }
};

test "requests (#427): open, each file's serial or why one wasn't; waiting, how many are still open" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Fake = struct {
        fn open(ctx: *anyopaque, _: std.mem.Allocator, paths: []const []const u8, serials: []u64) ?[]const u8 {
            _ = ctx;
            for (paths, serials, 0..) |p, *s, k| {
                if (std.mem.endsWith(u8, p, "gone")) return "/r/gone: not opened";
                s.* = 7 + k;
            }
            return null;
        }
        fn waiting(ctx: *anyopaque, serials: []const u64) usize {
            _ = ctx;
            var n: usize = 0;
            for (serials) |s| n += @intFromBool(s == 7);
            return n;
        }
    };
    var t: TestHandler = .{};
    var h = t.handler();
    // A handler that doesn't open files: said.
    try testing.expect(std.mem.indexOf(u8, (try handle(a, h, "{\"id\":1,\"method\":\"open\",\"params\":{\"paths\":[\"/r/a\"]}}")).?, "-32601") != null);
    h.open = Fake.open;
    h.waiting = Fake.waiting;
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"serials\":[7,8]}}", (try handle(a, h, "{\"id\":1,\"method\":\"open\",\"params\":{\"paths\":[\"/r/a\",\"/r/b\"]}}")).?);
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32000,\"message\":\"/r/gone: not opened\"}}", (try handle(a, h, "{\"id\":2,\"method\":\"open\",\"params\":{\"paths\":[\"/r/gone\"]}}")).?);
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":1}", (try handle(a, h, "{\"id\":3,\"method\":\"waiting\",\"params\":{\"serials\":[7,8]}}")).?);
    // Relative paths (whose folder?), none, too many, not numbers: refused.
    var many: std.ArrayList(u8) = .empty;
    try many.appendSlice(a, "{\"id\":4,\"method\":\"open\",\"params\":{\"paths\":[");
    for (0..max_wait + 1) |k| try many.appendSlice(a, if (k == 0) "\"/a\"" else ",\"/a\"");
    try many.appendSlice(a, "]}}");
    for ([_][]const u8{
        "{\"id\":4,\"method\":\"open\",\"params\":{\"paths\":[\"a\"]}}",
        "{\"id\":4,\"method\":\"open\",\"params\":{\"paths\":[]}}",
        many.items,
        "{\"id\":4,\"method\":\"open\"}",
        "{\"id\":4,\"method\":\"waiting\",\"params\":{\"serials\":[\"7\"]}}",
        "{\"id\":4,\"method\":\"waiting\",\"params\":{\"serials\":[-1]}}",
    }) |line| try testing.expect(std.mem.indexOf(u8, (try handle(a, h, line)).?, "-32602") != null);
}

test "requests (#317): info, the running swala's rows; [] from a handler without them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t: TestHandler = .{};
    var h = t.handler();
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":[]}", (try handle(a, h, "{\"id\":1,\"method\":\"info\"}")).?);
    h.info = TestHandler.info;
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":[{\"key\":\"keymap\",\"label\":\"Keymap\",\"value\":\"vscode\"}]}", (try handle(a, h, "{\"id\":2,\"method\":\"info\"}")).?);
}

test "requests: list_commands, run_command with an author; errors as JSON-RPC errors" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t: TestHandler = .{};
    defer t.ran.deinit(testing.allocator);
    const h = t.handler();
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":[{\"name\":\"x\"}]}", (try handle(a, h, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"list_commands\"}")).?);
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"result\":null}", (try handle(a, h, "{\"id\":\"a\",\"method\":\"run_command\",\"params\":{\"name\":\"insert\",\"args\":{},\"author\":7}}")).?);
    try testing.expectEqualStrings("insert by 7 with object", t.ran.items);
    // A notification: run, no reply.
    try testing.expectEqual(null, try handle(a, h, "{\"method\":\"run_command\",\"params\":{\"name\":\"undo\"}}"));
    try testing.expectEqualStrings("insert by 7 with objectundo by 0 with nothing", t.ran.items);
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32000,\"message\":\"it failed\"}}", (try handle(a, h, "{\"id\":2,\"method\":\"run_command\",\"params\":{\"name\":\"fail\"}}")).?);
    // A command with a result: it's the reply's.
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"n\":3}}", (try handle(a, h, "{\"id\":4,\"method\":\"run_command\",\"params\":{\"name\":\"count\"}}")).?);
    for ([_]struct { []const u8, []const u8 }{
        .{ "{oops", "-32700" },
        .{ "[1]", "-32600" },
        .{ "{\"id\":3}", "-32600" },
        .{ "{\"id\":3,\"method\":\"explode\"}", "-32601" },
        .{ "{\"id\":3,\"method\":\"run_command\"}", "-32602" },
        .{ "{\"id\":3,\"method\":\"run_command\",\"params\":{\"name\":1}}", "-32602" },
        .{ "{\"id\":3,\"method\":\"run_command\",\"params\":{\"name\":\"x\",\"author\":-1}}", "-32602" },
        .{ "{\"id\":3,\"method\":\"run_command\",\"params\":{\"name\":\"x\",\"author\":99999999999}}", "-32602" },
        .{ "{\"id\":3,\"method\":\"run_command\",\"params\":{\"name\":\"x\",\"author\":1.5}}", "-32602" },
    }) |c| {
        const reply = (try handle(a, h, c[0])).?;
        try testing.expect(std.mem.indexOf(u8, reply, c[1]) != null);
    }
}

test "the socket path: $SWALA_SOCKET, else the runtime directory's" {
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("/s", socketPath(&buf, "/s", "/run/user/1").?);
    try testing.expectEqualStrings("/run/user/1/swala.sock", socketPath(&buf, null, "/run/user/1").?);
    try testing.expectEqual(null, socketPath(&buf, null, null));
    try testing.expectEqual(null, socketPath(&buf, "", ""));
}

test "a server answers over its socket; a second one finds it in use; stop is quick" {
    if (!served) return error.SkipZigTest;
    var sd: SockDir = .{ .tmp = undefined };
    try sd.init();
    defer sd.deinit();
    const dir = sd.path;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/swala.sock", .{dir});
    if (path.len > net.UnixAddress.max_len) return error.SkipZigTest;
    var t: TestHandler = .{};
    defer t.ran.deinit(testing.allocator);
    const s = try Server.start(testing.allocator, testing.io, path, t.handler());
    try testing.expectError(error.InUse, Server.start(testing.allocator, testing.io, path, t.handler()));
    const reply = try call(testing.allocator, testing.io, path, "list_commands", null);
    defer testing.allocator.free(reply);
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":[{\"name\":\"x\"}]}", reply);
    // A client that connects and says nothing doesn't hold up stop.
    const idle = try (try net.UnixAddress.init(path)).connect(testing.io);
    defer idle.close(testing.io);
    s.stop();
    // The socket is gone: a new server starts.
    const again = try Server.start(testing.allocator, testing.io, path, t.handler());
    again.stop();
}

test "an id that isn't a string, number or null is refused, however deep (never echoed)" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var t: TestHandler = .{};
    defer t.ran.deinit(testing.allocator);
    const deep = @as([300]u8, @splat('[')) ++ @as([300]u8, @splat(']'));
    for ([_][]const u8{ "{\"id\":" ++ &deep ++ ",\"method\":\"list_commands\"}", "{\"id\":{\"a\":1},\"method\":\"nope\"}", "{\"id\":true,\"method\":\"list_commands\"}" }) |line| {
        try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"id: a string, a number or null\"}}", (try handle(arena.allocator(), t.handler(), line)).?);
    }
}

test "start never deletes a file that isn't a socket; stop works when the socket file is gone" {
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    if (!served) return error.SkipZigTest;
    var sd: SockDir = .{ .tmp = undefined };
    try sd.init();
    defer sd.deinit();
    const tmp_dir = sd.dir;
    const dir = sd.path;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/notes.txt", .{dir});
    if (path.len > net.UnixAddress.max_len) return error.SkipZigTest;
    var t: TestHandler = .{};
    defer t.ran.deinit(testing.allocator);
    try tmp_dir.writeFile(testing.io, .{ .sub_path = "notes.txt", .data = "keep me" });
    try testing.expectError(error.Unavailable, Server.start(testing.allocator, testing.io, path, t.handler()));
    const kept = try tmp_dir.readFileAlloc(testing.io, "notes.txt", testing.allocator, .limited(64));
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("keep me", kept);
    const sock = try std.fmt.bufPrint(&path_buf, "{s}/s.sock", .{dir});
    const s = try Server.start(testing.allocator, testing.io, sock, t.handler());
    try tmp_dir.deleteFile(testing.io, "s.sock");
    // Another file at the path since: stop leaves it alone.
    try tmp_dir.writeFile(testing.io, .{ .sub_path = "s.sock", .data = "theirs" });
    s.stop();
    const theirs = try tmp_dir.readFileAlloc(testing.io, "s.sock", testing.allocator, .limited(64));
    defer testing.allocator.free(theirs);
    try testing.expectEqualStrings("theirs", theirs);
}

test "a notification gets no reply, not even for bad params" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var t: TestHandler = .{};
    defer t.ran.deinit(testing.allocator);
    for ([_][]const u8{
        "{\"method\":\"run_command\"}",
        "{\"method\":\"run_command\",\"params\":{}}",
        "{\"method\":\"run_command\",\"params\":{\"name\":\"x\",\"author\":-1}}",
    }) |line| try testing.expectEqual(null, try handle(arena.allocator(), t.handler(), line));
}

test "a notification is still run (JSON-RPC 2.0): open opens, with no reply" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const Fake = struct {
        var opened: usize = 0;
        fn open(_: *anyopaque, _: std.mem.Allocator, paths: []const []const u8, serials: []u64) ?[]const u8 {
            opened += paths.len;
            @memset(serials, 1);
            return null;
        }
    };
    var t: TestHandler = .{};
    var h = t.handler();
    h.open = Fake.open;
    try testing.expectEqual(null, try handle(arena.allocator(), h, "{\"jsonrpc\":\"2.0\",\"method\":\"open\",\"params\":{\"paths\":[\"/r/a\"]}}"));
    try testing.expectEqual(1, Fake.opened);
}

test "the socket is the user's only (0600), whatever the umask" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(testing.io, &dir_buf)];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/swala.sock", .{dir});
    if (path.len > net.UnixAddress.max_len) return error.SkipZigTest;
    var t: TestHandler = .{};
    defer t.ran.deinit(testing.allocator);
    const linux = std.os.linux;
    const old = linux.syscall1(.umask, 0);
    defer _ = linux.syscall1(.umask, old);
    const s = try Server.start(testing.allocator, testing.io, path, t.handler());
    defer s.stop();
    const st = try Io.Dir.cwd().statFile(testing.io, path, .{});
    try testing.expectEqual(0o600, st.permissions.toMode() & 0o777);
}

test "call refuses a path that isn't a socket without connecting to it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "notes.txt", .data = "mine" });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(testing.io, &dir_buf)];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/notes.txt", .{dir});
    if (path.len > net.UnixAddress.max_len) return error.SkipZigTest;
    try testing.expectError(error.NotASocket, call(testing.allocator, testing.io, path, "list_commands", null));
}

test "callWithin (#317): a swala that never answers is given up on in time" {
    if (!served) return error.SkipZigTest;
    var sd: SockDir = .{ .tmp = undefined };
    try sd.init();
    defer sd.deinit();
    const dir = sd.path;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/s", .{dir});
    if (path.len > net.UnixAddress.max_len) return error.SkipZigTest;
    // Listening, never accepting: a connect and a write go through.
    const address = try net.UnixAddress.init(path);
    var server = try address.listen(testing.io, .{});
    defer server.deinit(testing.io);
    const t0 = std.Io.Clock.awake.now(testing.io).nanoseconds;
    try testing.expectError(error.Timeout, callWithin(testing.allocator, testing.io, path, "info", null, 100));
    const ms = @divTrunc(std.Io.Clock.awake.now(testing.io).nanoseconds - t0, std.time.ns_per_ms);
    try testing.expect(ms >= 100 and ms < 2000);
    // One that answers: its reply.
    var t: TestHandler = .{};
    defer t.ran.deinit(testing.allocator);
    const live_path = try std.fmt.bufPrint(&path_buf, "{s}/live", .{dir});
    const live = try Server.start(testing.allocator, testing.io, live_path, t.handler());
    defer live.stop();
    const reply = try callWithin(testing.allocator, testing.io, live_path, "list_commands", null, 2000);
    defer testing.allocator.free(reply);
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":[{\"name\":\"x\"}]}", reply);
}

test "a reply's line (#317 review): its limit holds for the piece with the newline too" {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(testing.allocator);
    try testing.expectEqual(null, try appendLine(testing.allocator, &line, "abc", 4));
    try testing.expectError(error.StreamTooLong, appendLine(testing.allocator, &line, "de\n", 4));
    line.clearRetainingCapacity();
    try testing.expectEqual(null, try appendLine(testing.allocator, &line, "ab", 4));
    try testing.expectEqualStrings("abcd", (try appendLine(testing.allocator, &line, "cd\nrest", 4)).?);
}

test "remote (#615): not served off Linux and Windows, where no one checks who connects" {
    if (served) return error.SkipZigTest;
    try std.testing.expectError(error.Unavailable, Server.start(std.testing.allocator, std.testing.io, "swala-test.sock", undefined));
}

/// A folder for a test's sockets: its own under %LOCALAPPDATA% on
/// Windows (the checkout's may let others in, which `start` refuses).
const SockDir = struct {
    tmp: std.testing.TmpDir,
    buf: [std.fs.max_path_bytes]u8 = undefined,
    path: []const u8 = "",
    owned: bool = false,
    /// The folder, open.
    dir: Io.Dir = undefined,

    fn init(d: *SockDir) !void {
        d.tmp = testing.tmpDir(.{});
        refuse_elevated = false;
        if (builtin.os.tag != .windows) {
            d.path = d.buf[0..try d.tmp.dir.realPath(testing.io, &d.buf)];
            d.dir = d.tmp.dir;
            return;
        }
        const local = testing.environ.getWindows(std.unicode.wtf8ToWtf16LeStringLiteral("LOCALAPPDATA")) orelse return error.SkipZigTest;
        var n = std.unicode.wtf16LeToWtf8(&d.buf, local);
        var rand: [6]u8 = undefined;
        testing.io.random(&rand);
        n += (try std.fmt.bufPrint(d.buf[n..], "\\swala-test-{x}", .{rand})).len;
        d.path = d.buf[0..n];
        try Io.Dir.cwd().createDirPath(testing.io, d.path);
        d.dir = try Io.Dir.cwd().openDir(testing.io, d.path, .{});
        d.owned = true;
    }
    fn deinit(d: *SockDir) void {
        if (d.owned) {
            d.dir.close(testing.io);
            Io.Dir.cwd().deleteTree(testing.io, d.path) catch {};
        }
        d.tmp.cleanup();
        refuse_elevated = true;
    }
};

test "remote on Windows (#673 review): an elevated swala doesn't serve; nor in a folder others can reach into" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const log_level = std.testing.log_level;
    defer std.testing.log_level = log_level;
    std.testing.log_level = .err; // its warnings are expected (#62)
    var d: SockDir = .{ .tmp = undefined };
    try d.init();
    defer d.deinit();
    var t: TestHandler = .{};
    defer t.ran.deinit(testing.allocator);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var inherit_buf: [std.fs.max_path_bytes]u8 = undefined;
    var junction_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (win.elevated()) {
        refuse_elevated = true;
        try testing.expectError(error.Unavailable, Server.start(testing.allocator, testing.io, try std.fmt.bufPrint(&path_buf, "{s}\\e.sock", .{d.path}), t.handler()));
        refuse_elevated = false;
    }
    // Everyone let in: refused, and no socket made.
    const open_dir = try std.fmt.bufPrint(&path_buf, "{s}\\open", .{d.path});
    try Io.Dir.cwd().createDirPath(testing.io, open_dir);
    var grant_buf: [std.fs.max_path_bytes]u8 = undefined;
    var child = try std.process.spawn(testing.io, .{ .argv = &.{ "icacls", try std.fmt.bufPrint(&grant_buf, "{s}", .{open_dir}), "/grant", "*S-1-1-0:(F)" }, .stdout = .ignore, .stderr = .ignore });
    _ = try child.wait(testing.io);
    try testing.expect(win.holdPrivate(open_dir) == null);
    // Held, it can't be renamed away (and something else put in its
    // place) until the socket is private (#673 review).
    {
        const held = win.holdPrivate(d.path) orelse return error.TestUnexpectedResult;
        defer std.os.windows.CloseHandle(held);
        var moved_buf: [std.fs.max_path_bytes]u8 = undefined;
        const moved = try std.fmt.bufPrint(&moved_buf, "{s}-moved", .{d.path});
        if (Io.Dir.cwd().rename(d.path, Io.Dir.cwd(), moved, testing.io)) |_| {
            Io.Dir.cwd().rename(moved, Io.Dir.cwd(), d.path, testing.io) catch {};
            return error.TestUnexpectedResult;
        } else |_| {}
    }
    // Everyone given what's made inside (inherit-only, objects): the
    // socket would be theirs too (#673 review).
    const inherit_dir = try std.fmt.bufPrint(&inherit_buf, "{s}\\inherit", .{d.path});
    try Io.Dir.cwd().createDirPath(testing.io, inherit_dir);
    var grant = try std.process.spawn(testing.io, .{ .argv = &.{ "icacls", inherit_dir, "/grant", "*S-1-1-0:(OI)(IO)(F)" }, .stdout = .ignore, .stderr = .ignore });
    _ = try grant.wait(testing.io);
    try testing.expect(win.holdPrivate(inherit_dir) == null);
    // A junction to the open folder: refused.
    const junction = try std.fmt.bufPrint(&junction_buf, "{s}\\j", .{d.path});
    var link = try std.process.spawn(testing.io, .{ .argv = &.{ "cmd", "/c", "mklink", "/J", junction, open_dir }, .stdout = .ignore, .stderr = .ignore });
    _ = try link.wait(testing.io);
    try testing.expect(win.holdPrivate(junction) == null);
    // A junction is refused even to a private folder: what it leads to
    // can change after the check (#673 review).
    const private_dir = try std.fmt.bufPrint(&inherit_buf, "{s}\\private", .{d.path});
    try Io.Dir.cwd().createDirPath(testing.io, private_dir);
    std.os.windows.CloseHandle(win.holdPrivate(private_dir) orelse return error.TestUnexpectedResult);
    const to_private = try std.fmt.bufPrint(&junction_buf, "{s}\\jp", .{d.path});
    var link2 = try std.process.spawn(testing.io, .{ .argv = &.{ "cmd", "/c", "mklink", "/J", to_private, private_dir }, .stdout = .ignore, .stderr = .ignore });
    _ = try link2.wait(testing.io);
    try testing.expect(win.holdPrivate(to_private) == null);
    // A private folder reached through a junction higher up: refused
    // too, as what the junction leads to can change (#684 review).
    var sub_buf: [std.fs.max_path_bytes]u8 = undefined;
    try Io.Dir.cwd().createDirPath(testing.io, try std.fmt.bufPrint(&sub_buf, "{s}\\sub", .{private_dir}));
    try testing.expect(win.holdPrivate(try std.fmt.bufPrint(&sub_buf, "{s}\\sub", .{to_private})) == null);
    // Held, the folders above it can't be renamed away either (and a
    // junction put in their place).
    {
        const held = win.holdPrivate(try std.fmt.bufPrint(&sub_buf, "{s}\\sub", .{private_dir})) orelse return error.TestUnexpectedResult;
        defer std.os.windows.CloseHandle(held);
        var moved_buf: [std.fs.max_path_bytes]u8 = undefined;
        const moved = try std.fmt.bufPrint(&moved_buf, "{s}-moved", .{private_dir});
        if (Io.Dir.cwd().rename(private_dir, Io.Dir.cwd(), moved, testing.io)) |_| {
            Io.Dir.cwd().rename(moved, Io.Dir.cwd(), private_dir, testing.io) catch {};
            return error.TestUnexpectedResult;
        } else |_| {}
    }
    const sock = try std.fmt.bufPrint(grant_buf[0..], "{s}\\s.sock", .{open_dir});
    try testing.expectError(error.Unavailable, Server.start(testing.allocator, testing.io, sock, t.handler()));
    try testing.expectEqual(There.nothing, there(testing.io, sock));
    // A stale socket in a folder others reach into: refused before it's
    // touched, not deleted and served (#673 review).
    const stale_dir = try std.fmt.bufPrint(&inherit_buf, "{s}\\stale", .{d.path});
    try Io.Dir.cwd().createDirPath(testing.io, stale_dir);
    const stale = try std.fmt.bufPrint(&junction_buf, "{s}\\s.sock", .{stale_dir});
    var left = try (try net.UnixAddress.init(stale)).listen(testing.io, .{});
    left.deinit(testing.io);
    try testing.expectEqual(There.socket, there(testing.io, stale));
    var grant2 = try std.process.spawn(testing.io, .{ .argv = &.{ "icacls", stale_dir, "/grant", "*S-1-1-0:(F)" }, .stdout = .ignore, .stderr = .ignore });
    _ = try grant2.wait(testing.io);
    try testing.expectError(error.Unavailable, Server.start(testing.allocator, testing.io, stale, t.handler()));
    try testing.expectEqual(There.socket, there(testing.io, stale));
}

test "remote on Windows (#673): the socket is the user's alone, its folder made; the path in %LOCALAPPDATA%" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var sd: SockDir = .{ .tmp = undefined };
    try sd.init();
    defer sd.deinit();
    const tmp_dir = sd.dir;
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    @memcpy(dir_buf[0..sd.path.len], sd.path);
    const dir = dir_buf[0..sd.path.len];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}\\new\\swala.sock", .{dir});
    if (path.len > net.UnixAddress.max_len) return error.SkipZigTest;
    var t: TestHandler = .{};
    defer t.ran.deinit(testing.allocator);
    const s = try Server.start(testing.allocator, testing.io, path, t.handler());
    defer s.stop();
    try testing.expect(win.isSocket(path));
    try testing.expect(try win.onlyUser(path));
    // A file that isn't a socket isn't one.
    try tmp_dir.writeFile(testing.io, .{ .sub_path = "notes.txt", .data = "x" });
    const notes = try std.fmt.bufPrint(dir_buf[dir.len..], "\\notes.txt", .{});
    try testing.expect(!win.isSocket(dir_buf[0 .. dir.len + notes.len]));

    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expectEqual(null, socketPathIn(&buf, &env));
    try env.put("LOCALAPPDATA", "C:\\Users\\a\\AppData\\Local");
    try testing.expectEqualStrings("C:\\Users\\a\\AppData\\Local\\swala\\swala.sock", socketPathIn(&buf, &env).?);
    try env.put("XDG_RUNTIME_DIR", "C:\\run");
    try testing.expectEqualStrings("C:\\Users\\a\\AppData\\Local\\swala\\swala.sock", socketPathIn(&buf, &env).?);
    try env.put("SWALA_SOCKET", "C:\\s.sock");
    try testing.expectEqualStrings("C:\\s.sock", socketPathIn(&buf, &env).?);
}

test "the socket path from the environment (#673): $SWALA_SOCKET, else the runtime directory's" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // above
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try env.put("LOCALAPPDATA", "/l");
    try testing.expectEqual(null, socketPathIn(&buf, &env));
    try env.put("XDG_RUNTIME_DIR", "/run/user/1");
    try testing.expectEqualStrings("/run/user/1/swala.sock", socketPathIn(&buf, &env).?);
    try env.put("SWALA_SOCKET", "/s");
    try testing.expectEqualStrings("/s", socketPathIn(&buf, &env).?);
}
