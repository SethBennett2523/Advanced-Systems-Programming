//! Task 2: sharing data via get_data.
//! Expected output:
//!   fiber 1: 10
//!   fiber 2: 11

const std = @import("std");
const fiber = @import("fiber");

fn func1() void {
    // getDataAs(i32) is get_data with the cast done for us: the pointer we
    // passed to spawn, as an *i32.
    const dp = fiber.getDataAs(i32).?;
    std.debug.print("fiber 1: {d}\n", .{dp.*});
    dp.* += 1;
    fiber.fiberExit();
}

fn func2() void {
    const dp = fiber.getDataAs(i32).?;
    std.debug.print("fiber 2: {d}\n", .{dp.*});
    fiber.fiberExit();
}

pub fn main() !void {
    fiber.init(std.heap.page_allocator);
    defer fiber.deinit();

    // Both fibers get a pointer to the same d, so fiber 2 sees fiber 1's change.
    var d: i32 = 10;
    try fiber.spawn(func1, &d); // spawn allocates the Fiber; the scheduler frees it
    try fiber.spawn(func2, &d);
    fiber.doIt();
}
