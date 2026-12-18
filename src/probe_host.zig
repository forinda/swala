// SPDX-License-Identifier: MIT

//! The grammar probe's child side alone (#362), for the tests: what
//! `swala --plugin probe <library> <symbol>` runs, without the rest of
//! swala (a test binary can't run swala's `main`).

const std = @import("std");
const probe = @import("syntax/probe.zig");

pub fn main(init: std.process.Init) !u8 {
    // Probes run on Linux only (`probe.run`).
    if (comptime @import("builtin").os.tag != .linux) return 1;
    const args = init.minimal.args.vector;
    if (args.len != 3) return 1;
    return probe.childMain(init.gpa, init.io, std.mem.span(args[1]), std.mem.span(args[2]));
}
