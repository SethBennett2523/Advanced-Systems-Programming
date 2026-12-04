//! Task 3: yield.
//! Expected output:
//!   fiber 1 before
//!   fiber 2
//!   fiber 1 after

const std = @import("std");
const fiber = @import("fiber");

// func1: print before; fiber.yield(); print after; fiberExit
// func2: print "fiber 2"; fiberExit

pub fn main() void {
    // TODO: implement
    std.debug.print("task3_yield: not implemented yet\n", .{});
}
