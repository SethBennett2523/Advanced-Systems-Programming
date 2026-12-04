//! Zig bindings for the provided context library (`ct_lib/context.s`,
//! `ct_lib/context.h`). The assembly saves/restores the System V x86-64
//! callee-saved registers plus the instruction and stack pointers.

const std = @import("std");

/// Must be `extern struct` so the field order and layout match the C header.
/// (The brief writes it as a plain `struct`; Zig is free to reorder those.)
pub const Context = extern struct {
    rip: ?*anyopaque = null,
    rsp: ?*anyopaque = null,
    rbx: ?*anyopaque = null,
    rbp: ?*anyopaque = null,
    r12: ?*anyopaque = null,
    r13: ?*anyopaque = null,
    r14: ?*anyopaque = null,
    r15: ?*anyopaque = null,
};

/// Saves the current execution state into `c`. "Returns twice": once now,
/// and again every time `set_context(c)` is called later.
pub extern fn get_context(c: *Context) c_int;

/// Restores `c` and jumps to `c.rip`. Never returns to the caller.
pub extern fn set_context(c: *const Context) noreturn;

/// Saves the current state into `out` and switches to `in`.
pub extern fn swap_context(out: *Context, in: *const Context) void;

test "Context layout matches context.h (8 pointers, rip first, rsp second)" {
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(Context));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(Context, "rip"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(Context, "rsp"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(Context, "rbx"));
    try std.testing.expectEqual(@as(usize, 56), @offsetOf(Context, "r15"));
}
