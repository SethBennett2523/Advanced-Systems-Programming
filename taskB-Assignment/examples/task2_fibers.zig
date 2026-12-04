//! Task 2: Fiber + Scheduler.
//! Expected output:
//!   fiber 1
//!   fiber 2

const std = @import("std");
const fiber = @import("fiber");
const Fiber = fiber.Fiber;

fn func1() void {
    std.debug.print("fiber 1\n", .{});
    fiber.fiberExit(); // back to the scheduler; this fiber never runs again
}

fn func2() void {
    std.debug.print("fiber 2\n", .{});
    fiber.fiberExit();
}

pub fn main() !void {
    fiber.init(std.heap.page_allocator);
    defer fiber.deinit();

    // The brief's style: we own f1 and f2 and hand them to the scheduler
    // (s.spawn(&f1) in the C++ version). Each gets its own mmap'd stack.
    var f1 = try Fiber.init(func1, null, Fiber.default_stack_size, fiber.trampoline);
    defer f1.deinit();
    var f2 = try Fiber.init(func2, null, Fiber.default_stack_size, fiber.trampoline);
    defer f2.deinit();

    try fiber.s.spawnFiber(&f1);
    try fiber.s.spawnFiber(&f2);
    fiber.doIt(); // runs f1, then f2, then returns when the queue is empty
}
