//! Task 1a: get_context/set_context loop.
//! Expected output:
//!   a message
//!   a message
//!
//! The brief's pseudo code:
//!   x = 0
//!   c = get_context
//!   print "a message"
//!   if x == 0: x += 1; set_context(c)

const std = @import("std");
const fiber = @import("fiber");
const ctx = fiber.context;

pub fn main() void {
    // `volatile` makes every read and write of x go to memory. get_context
    // "returns twice": the second time is when set_context jumps back. Zig
    // (LLVM) doesn't know an extern function can do that, so without
    // volatile it may keep x in a register, and set_context would restore
    // the register's old value (0), so the loop would never end.
    var x: i32 = 0;
    const xp: *volatile i32 = &x;

    // Saves rip (the return address: the line after this call), rsp and the
    // callee-saved registers into c.
    var c: ctx.Context = .{};
    _ = ctx.get_context(&c);

    // We get here twice: once normally, and once more after set_context below.
    std.debug.print("a message\n", .{});

    if (xp.* == 0) {
        xp.* += 1;
        // Jumps back to where get_context returned, with its stack pointer
        // and registers. It never returns here.
        ctx.set_context(&c);
    }
}
