// The source of sample.wasm, a module the reader's tests read: memory,
// data, a mutable global, a table of function pointers, imports and exports.
// Rebuild: zig build-exe sample.zig -target wasm32-freestanding -O ReleaseSmall -fno-entry -rdynamic
extern "swala" fn log(ptr: [*]const u8, len: usize) void;

var counter: u32 = 7;
const greeting = "hello from wasm";

fn double(x: u32) u32 {
    return x * 2;
}
fn square(x: u32) u32 {
    return x * x;
}
const ops = [_]*const fn (u32) u32{ &double, &square };

export fn tick(n: u32) u32 {
    counter +%= n;
    log(greeting.ptr, greeting.len);
    return ops[counter % 2](counter);
}

export fn sum(a: i64, b: f64) f64 {
    return @as(f64, @floatFromInt(a)) + b;
}
