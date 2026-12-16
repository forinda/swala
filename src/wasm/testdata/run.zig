// SPDX-License-Identifier: MIT

//! Built into run.wasm for the interpreter's tests:
//! zig build-exe run.zig -target wasm32-freestanding -O ReleaseSmall -fno-entry -rdynamic

extern "swala" fn log(ptr: [*]const u8, len: usize) void;

/// Fibonacci by recursion and a loop: calls n deep.
export fn fib(n: u32) u32 {
    return if (n < 2) n else fib(n - 1) + fib(n - 2);
}

/// The sum 0..n by a 128-bit multiply (compiler_rt calls).
export fn sumTo(n: u64) u64 {
    var s: u64 = 0;
    var i: u64 = 1;
    while (i <= n) : (i += 1) s +%= i;
    return s;
}

/// Floating point: sqrt(a² + b²).
export fn hypot(a: f64, b: f64) f64 {
    return @sqrt(a * a + b * b);
}

/// Signed division: traps on zero and on overflow.
export fn div(a: i32, b: i32) i32 {
    return @divTrunc(a, b);
}

/// `unreachable`: a trap.
export fn trap() void {
    unreachable;
}

/// Loops forever: only fuel stops it.
export fn spin() void {
    var x: u32 = 0;
    while (true) {
        x +%= 1;
        @import("std").mem.doNotOptimizeAway(x);
    }
}

var buf: [64]u8 = undefined;

/// Fills `buf` with a greeting and logs it: memory, data, an import.
export fn hello(n: u32) u32 {
    const msg = "hello, swala";
    @memcpy(buf[0..msg.len], msg);
    @memset(buf[msg.len..][0..n], '!');
    log(&buf, msg.len + n);
    return msg.len + n;
}

/// Hands `ptr` and `len` to the host as they are, touching nothing first.
export fn say(ptr: [*]const u8, len: usize) void {
    log(ptr, len);
}

const Op = *const fn (u32, u32) callconv(.c) u32;
fn add(a: u32, b: u32) callconv(.c) u32 {
    return a +% b;
}
fn mul(a: u32, b: u32) callconv(.c) u32 {
    return a *% b;
}
var ops = [_]Op{ &add, &mul };

/// An indirect call through the table.
export fn apply(which: u32, a: u32, b: u32) u32 {
    const f = @as(*volatile Op, &ops[which % 2]).*;
    return f(a, b);
}

/// Grows memory by `pages`: the old size, or -1.
export fn grow(pages: u32) i32 {
    return @wasmMemoryGrow(0, pages);
}

/// A saturating float to int conversion.
export fn sat(x: f32) i32 {
    return @intFromFloat(@max(-2147483648.0, @min(x, 2147483520.0)));
}

/// Counts leading zeros of a 64-bit value.
export fn clz(x: u64) u32 {
    return @clz(x);
}

/// A loop the compiler can't fold: a hash over `n` steps.
export fn mix(n: u32) u32 {
    var h: u32 = 2166136261;
    var i: u32 = 0;
    while (i < n) : (i += 1) h = (h ^ (i & 0xff)) *% 16777619;
    return h;
}

var block: [1 << 16]u8 = undefined;

/// Memory work: `n` passes filling 64 KiB byte by byte, then a checksum.
export fn fill(n: u32) u32 {
    var pass: u32 = 0;
    while (pass < n) : (pass += 1) {
        for (&block, 0..) |*b, i| b.* = @truncate(i +% pass);
        @import("std").mem.doNotOptimizeAway(block[pass & 0xffff]);
    }
    var s: u32 = 0;
    for (block) |b| s +%= b;
    return s;
}
