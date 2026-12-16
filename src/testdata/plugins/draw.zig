// SPDX-License-Identifier: MIT

//! A code plugin for code_plugin.zig's tests (#234), built into draw.wasm:
//! zig build-exe draw.zig -target wasm32-freestanding -O ReleaseSmall -fno-entry -rdynamic

const swala = struct {
    extern "swala" fn log(ptr: [*]const u8, len: u32) void;
    extern "swala" fn panel_cols(panel: u32) u32;
    extern "swala" fn panel_rows(panel: u32) u32;
    extern "swala" fn panel_put(panel: u32, col: u32, row: u32, ptr: [*]const u8, len: u32, style: u32) void;
    extern "swala" fn panel_clear(panel: u32) void;
    extern "swala" fn theme_dark() u32;
    extern "swala" fn timer(ms: u32) void;
};

var ticks: u32 = 0;

fn put(col: u32, row: u32, text: []const u8, style: u32) void {
    swala.panel_put(0, col, row, text.ptr, text.len, style);
}

/// Logs "started", writes "ready" on row 1 and asks for a tick in
/// 100 ms; refuses any API but 1.
export fn init(api: u32) i32 {
    if (api != 1) return 1;
    const msg = "started";
    swala.log(msg, msg.len);
    put(0, 1, "ready", 0);
    swala.timer(100);
    return 0;
}

/// Draws "tick N" and the panel's size, then asks again in 100 ms.
export fn tick(now: i64) void {
    _ = now;
    ticks += 1;
    swala.panel_clear(0);
    var buf = "tick 0000 cols 000 dark 0".*;
    var n = ticks;
    var i: usize = 8;
    while (i >= 5) : (i -= 1) {
        buf[i] = '0' + @as(u8, @intCast(n % 10));
        n /= 10;
    }
    const cols = swala.panel_cols(0);
    buf[15] = '0' + @as(u8, @intCast(cols / 100 % 10));
    buf[16] = '0' + @as(u8, @intCast(cols / 10 % 10));
    buf[17] = '0' + @as(u8, @intCast(cols % 10));
    buf[24] = '0' + @as(u8, @intCast(swala.theme_dark()));
    put(0, 0, buf[0..25], 2);
    // The last row, past the right edge: clipped.
    put(swala.panel_cols(0) - 2, swala.panel_rows(0) - 1, "éxyz", 5);
    swala.timer(100);
}

/// 'q' clears the panel and is taken; the rest aren't.
export fn key(panel: u32, code: u32, mods: u32) i32 {
    _ = mods;
    if (code != 'q') return 0;
    swala.panel_clear(panel);
    return 1;
}

/// Marks the cell clicked with a `*`.
export fn click(panel: u32, col: u32, row: u32) void {
    swala.panel_put(panel, col, row, "*", 1, 3);
}

/// Tests call it to read memory out of bounds through the host.
export fn bad_put() void {
    swala.panel_put(0, 0, 0, @ptrFromInt(0xffff_fff0), 64, 0);
}
