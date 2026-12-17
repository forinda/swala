// SPDX-License-Identifier: MIT

//! A code plugin for code_plugin.zig's tests (#268), built into
//! settings.wasm: it draws its `pets.kind` setting on row 0, at init and
//! when told settings changed; row 1 says what a missing key and a short
//! buffer give.
//! zig build-exe settings.zig -target wasm32-freestanding -O ReleaseSmall -fno-entry -rdynamic

const swala = struct {
    extern "swala" fn panel_put(panel: u32, col: u32, row: u32, ptr: [*]const u8, len: u32, style: u32) void;
    extern "swala" fn panel_clear(panel: u32) void;
    extern "swala" fn setting(key_ptr: [*]const u8, key_len: u32, out_ptr: [*]u8, out_cap: u32) i32;
};

fn draw() void {
    swala.panel_clear(0);
    var buf: [64]u8 = undefined;
    const key = "pets.kind";
    const n = swala.setting(key, key.len, &buf, buf.len);
    if (n >= 0 and n <= buf.len) swala.panel_put(0, 0, 0, &buf, @intCast(n), 0);
    const none = "pets.nope";
    var tiny: [2]u8 = undefined;
    const missing = swala.setting(none, none.len, &tiny, tiny.len);
    const short = swala.setting(key, key.len, &tiny, tiny.len);
    var line = "missing 0 short 0".*;
    line[8] = if (missing == -1) 'y' else 'n';
    line[16] = if (short == n) 'y' else 'n';
    swala.panel_put(0, 0, 1, &line, line.len, 0);
}

export fn init(api: u32) i32 {
    if (api != 1) return 1;
    draw();
    return 0;
}

export fn tick(now: i64) void {
    _ = now;
}

export fn settings_changed() void {
    draw();
}
