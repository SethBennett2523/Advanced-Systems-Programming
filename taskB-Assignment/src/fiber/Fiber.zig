//! One fiber: its own stack, a saved CPU context, the entry function and an
//! optional user data pointer.

const std = @import("std");
const Context = @import("context.zig").Context;

const Fiber = @This();

pub const State = enum { ready, running, waiting, done };

pub const EntryFn = *const fn () void;

/// Default for examples. The monitor uses bigger stacks (TLS is stack hungry).
pub const default_stack_size = 16 * 1024;

context: Context = .{},
/// Whole mapping, including the guard page at the low end.
stack: []align(std.heap.page_size_min) u8,
func: EntryFn,
data: ?*anyopaque,
state: State = .ready,
/// True when the scheduler allocated this fiber (via `spawn(fn, data)`) and so
/// must free it after it finishes.
owned: bool = false,

/// Allocate a stack (mmap + PROT_NONE guard page) and prepare `context` so
/// that switching to it starts executing `trampoline`.
pub fn init(func: EntryFn, data: ?*anyopaque, stack_size: usize, trampoline: *const fn () callconv(.c) noreturn) !Fiber {
    // TODO(M2):
    //   1. mmap(stack_size + page) RW, mprotect the lowest page PROT_NONE.
    //   2. ctx.rsp = initialStackPointer(stack)
    //   3. ctx.rip = trampoline, ctx.rbp = null (ends stack traces cleanly)
    _ = func;
    _ = data;
    _ = stack_size;
    _ = trampoline;
    @panic("TODO: Fiber.init");
}

pub fn deinit(self: *Fiber) void {
    // TODO(M2): munmap(self.stack)
    _ = self;
    @panic("TODO: Fiber.deinit");
}

pub fn getContext(self: *Fiber) *Context {
    return &self.context;
}

pub fn getData(self: *const Fiber) ?*anyopaque {
    return self.data;
}

/// Where `rsp` should start for a fresh fiber whose stack is `stack`.
/// Stacks grow down, so start at the top, then:
///   align down to 16, subtract the 128-byte red zone, subtract 8 so that
///   at function entry (rsp + 8) % 16 == 0, as if a `call` pushed a return address.
pub fn initialStackPointer(stack: []u8) usize {
    // TODO(M1): implement the three steps above (cast via usize; you can't AND a pointer).
    _ = stack;
    @panic("TODO: Fiber.initialStackPointer");
}

const implemented = false;

test "initialStackPointer gives an ABI-correct entry alignment" {
    if (!implemented) return error.SkipZigTest;
    var buf: [4096 + 7]u8 = undefined;
    const sp = initialStackPointer(buf[3..]);
    try std.testing.expectEqual(@as(usize, 8), sp % 16);
    try std.testing.expect(sp <= @intFromPtr(&buf[3]) + 4096 - 128);
}
