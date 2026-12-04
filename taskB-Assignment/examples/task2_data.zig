//! Task 2: sharing data via get_data.
//! Expected output:
//!   fiber 1: 10
//!   fiber 2: 11

const std = @import("std");
const fiber = @import("fiber");

// func1: dp = fiber.getDataAs(i32).?; print dp.*; dp.* += 1; fiberExit
// func2: print dp.*; fiberExit
// main: var d: i32 = 10; spawn(func1, &d); spawn(func2, &d); doIt

pub fn main() void {
    // TODO: implement
    std.debug.print("task2_data: not implemented yet\n", .{});
}
