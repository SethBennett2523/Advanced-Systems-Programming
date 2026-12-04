//! Task 2: the foo example of Task 1 reworked to use the Fiber class
//! The brief's pseudo code:
//!   set f by creating fiber with foo
//!   set c calling method function get_context from f
//!   call set_context with c
//! Expected output:
//!   you called foo

const std = @import("std");
const fiber = @import("fiber");
const ctx = fiber.context;
const Fiber = fiber.Fiber;

fn foo() void {
    std.debug.print("you called foo\n", .{});
}

/// Where the fiber starts (its rip). Fiber.init takes this "entry" function:
/// later the scheduler's trampoline goes here, which calls the body and then
/// fiber_exit. With no scheduler yet, foo can't return to main (it runs on a
/// different stack, with no return address), so we end the process instead,
/// as Task 1's foo did.
fn start() callconv(.c) noreturn {
    foo();
    std.process.exit(0);
}

pub fn main() !void {
    // The Fiber class does the Task 1 work for us: an mmap'd stack (with a guard
    // page), rsp aligned per the Sys V ABI, and rip pointing at `start`.
    var f = try Fiber.init(foo, null, Fiber.default_stack_size, start);
    defer f.deinit(); // never reached: start() exits the process

    const c = f.getContext();
    ctx.set_context(c);
}
