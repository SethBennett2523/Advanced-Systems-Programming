//! Task 2: Fiber + Scheduler.
//! Expected output:
//!   fiber 1
//!   fiber 2

const std = @import("std");
const fiber = @import("fiber");

// fn func1() void { print("fiber 1"); fiber.fiberExit(); }
// fn func2() void { print("fiber 2"); fiber.fiberExit(); }
// main: fiber.init(gpa); create f1, f2; s.spawnFiber(&f1); s.spawnFiber(&f2); fiber.doIt();

pub fn main() void {
    // TODO: implement 
    std.debug.print("task2_fibers: not implemented yet\n", .{});
}
