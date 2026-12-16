// SPDX-License-Identifier: MIT

//! A code plugin that never returns from tick, for code_plugin.zig's tests (#234):
//! zig build-exe spin.zig -target wasm32-freestanding -O ReleaseSmall -fno-entry -rdynamic

extern "swala" fn timer(ms: u32) void;

/// Asks for a tick in 33 ms.
export fn init(api: u32) i32 {
    _ = api;
    timer(33);
    return 0;
}

/// Never returns: the runner must stop it when its fuel runs out.
export fn tick(now: i64) void {
    var x: i64 = now;
    while (true) {
        x +%= 1;
        asm volatile ("" ::: .{ .memory = true });
    }
}
