//! Task 1b: run foo, then goo, each on its own stack via set_context.
//! Expected output:
//!   you called foo
//!   you called goo

const std = @import("std");
const fiber = @import("fiber");
const ctx = fiber.context;

// Each function gets its own stack: 4096-byte arrays, as in the brief's pseudo code
// (Task 2 uses mmap).
// Global, so they outlive main's frame. align(16) for the ABI.
var foo_stack: [4096]u8 align(16) = undefined;
var goo_stack: [4096]u8 align(16) = undefined;

var foo_ctx: ctx.Context = .{};
var goo_ctx: ctx.Context = .{};

/// Runs on foo_stack. It can't return: there is no return address on its
/// stack, because nothing `call`ed it (set_context jumped to it). So it ends
/// by switching to goo instead.
fn foo() callconv(.c) noreturn {
    std.debug.print("you called foo\n", .{});
    ctx.set_context(&goo_ctx);
}

/// Runs on goo_stack. The end of the program: exit the process.
fn goo() callconv(.c) noreturn {
    std.debug.print("you called goo\n", .{});
    std.process.exit(0);
}

/// A context that starts `func` on `stack` the first time it is set.
fn makeContext(func: *const fn () callconv(.c) noreturn, stack: []u8) ctx.Context {
    return .{
        .rip = @ptrCast(@constCast(func)),
        // Stack top, 16-byte aligned, minus the red zone, minus 8 (see
        // Fiber.initialStackPointer for why).
        .rsp = @ptrFromInt(fiber.Fiber.initialStackPointer(stack)),
    };
}

pub fn main() void {
    foo_ctx = makeContext(&foo, &foo_stack);
    goo_ctx = makeContext(&goo, &goo_stack);
    // set_context loads foo's rsp, pushes foo's address and `ret`s into it.
    ctx.set_context(&foo_ctx);
}
