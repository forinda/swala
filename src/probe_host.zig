// SPDX-License-Identifier: MIT

//! The grammar probe's child side alone (#362), for the tests: what
//! `swala --plugin probe <library> <symbol>` runs, without the rest of
//! swala (a test binary can't run swala's `main`).

const std = @import("std");
const probe = @import("syntax/probe.zig");

pub fn main(init: std.process.Init) !u8 {
    // Probes run on Linux and Windows (`probe.run`, #672).
    const os = @import("builtin").os.tag;
    if (comptime os != .linux and os != .windows) return 1;
    // Windows hands over one UTF-16 command line: split as UTF-8.
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) return 1;
    return probe.childMain(init.gpa, init.io, args[1], args[2]);
}
