//! Task 1a: get_context/set_context loop.
//! Expected output:
//!   a message
//!   a message

const std = @import("std");
const fiber = @import("fiber");

// Pseudo code from the brief:
//   x = 0  (mark it volatile: `const xp: *volatile i32 = &x;`)
//   c = get_context
//   print "a message"
//   if x == 0: x += 1; set_context(c)
// Why volatile? get_context "returns twice"; without it the compiler may
// keep x in a register whose old value set_context restores.

pub fn main() void {
    // TODO: implement
    std.debug.print("task1_getset: not implemented yet\n", .{});
}
