//! Task 1b: run foo, then goo, each on its own stack via set_context.
//! Expected output:
//!   you called foo
//!   you called goo

const std = @import("std");
const fiber = @import("fiber");

// Steps:
//   var foo_stack: [4096]u8 align(16) = undefined;
//   sp = fiber.Fiber.initialStackPointer(&foo_stack)
//   c.rip = @ptrCast(@constCast(&foo)); c.rsp = @ptrFromInt(sp);
//   set_context(&c)
// foo can't return (no return address on its stack): it ends by set_context-ing
// into goo's context; goo ends with std.process.exit(0).

pub fn main() void {
    // TODO: implement
    std.debug.print("task1_stacks: not implemented yet\n", .{});
}
