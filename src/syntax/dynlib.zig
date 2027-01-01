// SPDX-License-Identifier: MIT
//! A grammar library loaded and a function looked up in it (#672):
//! std's `DynLib` where it has one, Windows' own loader where it hasn't
//! (Zig 0.17's has no Windows support). The library is trusted: it runs
//! as swala (`probe.zig` tries it in a child first).
//!
//! LoadLibraryExW: https://learn.microsoft.com/en-us/windows/win32/api/libloaderapi/nf-libloaderapi-loadlibraryexw

const std = @import("std");
const builtin = @import("builtin");

/// Why a library wasn't opened: not loaded, or its path too long.
pub const Error = error{ CannotLoad, NameTooLong };

/// A library open: a grammar stays loaded while swala runs (`close` is
/// the probe's).
pub const Lib = if (builtin.os.tag == .windows) struct {
    module: *anyopaque,

    const win = struct {
        extern "kernel32" fn LoadLibraryExW(name: [*:0]const u16, file: ?*anyopaque, flags: u32) callconv(.winapi) ?*anyopaque;
        extern "kernel32" fn GetProcAddress(module: *anyopaque, name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
        extern "kernel32" fn FreeLibrary(module: *anyopaque) callconv(.winapi) c_int;
        extern "kernel32" fn GetFullPathNameW(name: [*:0]const u16, len: u32, buf: [*]u16, file: ?*?[*:0]u16) callconv(.winapi) u32;
        /// What it needs looked for in its own folder and System32 only:
        /// never the working folder or `PATH` (LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR
        /// | LOAD_LIBRARY_SEARCH_SYSTEM32; the path must be absolute).
        const search_own_and_system = 0x100 | 0x800;
    };

    /// Loads the library at `path`; `close` it.
    pub fn open(path: []const u8) Error!@This() {
        var wide: [std.fs.max_path_bytes:0]u16 = undefined;
        if (path.len >= wide.len) return error.NameTooLong;
        const n = std.unicode.wtf8ToWtf16Le(&wide, path) catch return error.CannotLoad;
        wide[n] = 0;
        // A relative path would be looked for along the whole search path:
        // made absolute against the working folder first.
        var full: [std.fs.max_path_bytes:0]u16 = undefined;
        const len = win.GetFullPathNameW(&wide, full.len, &full, null);
        if (len == 0 or len >= full.len) return error.NameTooLong;
        full[len] = 0;
        return .{ .module = win.LoadLibraryExW(&full, null, win.search_own_and_system) orelse return error.CannotLoad };
    }

    /// The symbol `name` as `T`, or null: it lives only until `close`.
    pub fn lookup(lib: *@This(), comptime T: type, name: [:0]const u8) ?T {
        return @ptrCast(win.GetProcAddress(lib.module, name.ptr) orelse return null);
    }

    /// Unloads it: nothing looked up in it may be used after.
    pub fn close(lib: *@This()) void {
        _ = win.FreeLibrary(lib.module);
    }
} else struct {
    inner: std.DynLib,

    /// Loads the library at `path`; `close` it.
    pub fn open(path: []const u8) (Error || std.DynLib.Error)!@This() {
        return .{ .inner = try std.DynLib.open(path) };
    }

    /// The symbol `name` as `T`, or null: it lives only until `close`.
    pub fn lookup(lib: *@This(), comptime T: type, name: [:0]const u8) ?T {
        return lib.inner.lookup(T, name);
    }

    /// Unloads it: nothing looked up in it may be used after.
    pub fn close(lib: *@This()) void {
        lib.inner.close();
    }
};
