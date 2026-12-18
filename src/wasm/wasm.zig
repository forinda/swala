// SPDX-License-Identifier: MIT

//! swala's WebAssembly runtime (E43, #229): modules read, validated and
//! run by an interpreter written here, for plugins that run code. It uses
//! nothing of the editor, so it can stand alone.

pub const reader = @import("reader.zig");
pub const Module = reader.Module;
pub const parse = reader.parse;
pub const validate = @import("validate.zig");
pub const Instance = @import("Instance.zig");

test {
    _ = reader;
    _ = validate;
    _ = Instance;
    _ = @import("interp.zig");
    _ = @import("spec_test.zig");
    _ = @import("gen_test.zig");
    _ = @import("verify.zig");
}
