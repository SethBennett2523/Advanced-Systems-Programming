//! Task 2: the brief's scheduler pseudo code, literally, with get_context at the
//! top of do_it instead of the swap_context loop in src/fiber/Scheduler.zig.
//!   method do_it:
//!     call get_context with context_        # fiber_exit comes back here
//!     if fibers_ is not empty:
//!       set f by popping from fibers_
//!       call set_context with f's context
//!   method fiber_exit:
//!     call set_context with context_
//! Expected output:
//!   fiber 1
//!   fiber 2
//!
//! It works because everything that changes between the two returns from
//! get_context (the queue, `current`) lives in global memory, which the
//! compiler must reload after an extern call. The library's scheduler uses
//! swap_context instead, so no function ever "returns twice" and no local
//! variable can be stale (README, "Task 2").

const std = @import("std");
const fiber = @import("fiber");
const ctx = fiber.context;
const Fiber = fiber.Fiber;

var fibers: fiber.Deque(*Fiber) = .empty;
var context: ctx.Context = .{};
var current: ?*Fiber = null;

fn spawn(f: *Fiber) !void {
    try fibers.pushBack(std.heap.page_allocator, f);
}

fn doIt() void {
    // Saved once; every fiber_exit jumps back to just after this call.
    _ = ctx.get_context(&context);
    if (fibers.popFront()) |f| {
        current = f;
        ctx.set_context(f.getContext());
    }
}

fn fiberExit() noreturn {
    ctx.set_context(&context);
}

/// Every fiber's rip: run its body, then go back to the scheduler loop.
fn entry() callconv(.c) noreturn {
    current.?.func();
    fiberExit();
}

fn func1() void {
    std.debug.print("fiber 1\n", .{});
    fiberExit();
}

fn func2() void {
    std.debug.print("fiber 2\n", .{});
    fiberExit();
}

pub fn main() !void {
    var f1 = try Fiber.init(func1, null, Fiber.default_stack_size, entry);
    defer f1.deinit();
    var f2 = try Fiber.init(func2, null, Fiber.default_stack_size, entry);
    defer f2.deinit();
    try spawn(&f1);
    try spawn(&f2);
    doIt();
    fibers.deinit(std.heap.page_allocator);
}
