//! Task 3: yield.
//! Expected output:
//!   fiber 1 before
//!   fiber 2
//!   fiber 1 after

const std = @import("std");
const fiber = @import("fiber");

fn func1() void {
    std.debug.print("fiber 1 before\n", .{});
    // Go to the back of the run queue: fiber 2 runs, then we carry on here.
    fiber.yield();
    std.debug.print("fiber 1 after\n", .{});
    fiber.fiberExit();
}

fn func2() void {
    std.debug.print("fiber 2\n", .{});
    fiber.fiberExit();
}

pub fn main() !void {
    fiber.init(std.heap.page_allocator);
    defer fiber.deinit();
    try fiber.spawn(func1, null);
    try fiber.spawn(func2, null);
    fiber.doIt();
}
