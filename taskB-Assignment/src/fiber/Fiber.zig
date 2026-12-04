//! One fiber: its own stack, a saved CPU context, the entry function and an
//! optional user data pointer.

const std = @import("std");
const Context = @import("context.zig").Context;

const Fiber = @This();

pub const State = enum { ready, running, waiting, done };

pub const EntryFn = *const fn () void;

/// Default stack size. 16 KiB was enough for the examples, but a Debug
/// build calling the testing allocator (which records stack traces) from a
/// fiber overflowed it: the guard page turned that into a clean segfault.
/// 64 KiB is plenty, and costs nothing until touched (mmap is lazy). The
/// monitor uses bigger stacks still (TLS is stack hungry).
pub const default_stack_size = 64 * 1024;

context: Context = .{},
/// Whole mapping, including the guard page at the low end.
stack: []align(std.heap.page_size_min) u8,
func: EntryFn,
data: ?*anyopaque,
state: State = .ready,
/// Set by the reactor when it wakes this fiber: true if a timer did it
/// (the timeout of waitFdTimeout), false if the fd became ready.
timed_out: bool = false,
/// True when the scheduler allocated this fiber (via `spawn(fn, data)`) and so
/// must free it after it finishes.
owned: bool = false,

pub const InitError = error{OutOfMemory};

/// Allocate a stack (mmap + PROT_NONE guard page) and prepare `context` so
/// that switching to it starts executing `trampoline`.
///
///   low address                                         high address
///   [ guard page (no access) ][ usable stack ...... grows down <- top ]
///
/// The stack grows down towards the guard page, so an overflow touches the
/// guard page and segfaults at once, instead of silently overwriting
/// whatever memory lies below.
pub fn init(func: EntryFn, data: ?*anyopaque, stack_size: usize, trampoline: *const fn () callconv(.c) noreturn) InitError!Fiber {
    const linux = std.os.linux;
    const page = std.heap.page_size_min;
    // Round the stack up to whole pages, plus one page for the guard.
    const len = std.mem.alignForward(usize, stack_size, page) + page;

    const rc = linux.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    if (linux.errno(rc) != .SUCCESS) return error.OutOfMemory;
    const base: [*]align(page) u8 = @ptrFromInt(rc);
    const mapping = base[0..len];

    // The lowest page becomes the guard.
    if (linux.errno(linux.mprotect(mapping.ptr, page, .{})) != .SUCCESS) {
        _ = linux.munmap(mapping.ptr, len);
        return error.OutOfMemory;
    }

    return .{
        .stack = mapping,
        .func = func,
        .data = data,
        .context = .{
            // The first switch to this fiber "returns" into the trampoline,
            // which calls `func` and then exits the fiber.
            .rip = @ptrCast(@constCast(trampoline)),
            .rsp = @ptrFromInt(initialStackPointer(mapping[page..])),
            // rbp = 0 marks the outermost frame, so stack traces stop here.
            .rbp = null,
        },
    };
}

/// Free the stack. Only call this when the fiber isn't running (the
/// scheduler does it from its own stack, after the fiber has exited).
pub fn deinit(self: *Fiber) void {
    _ = std.os.linux.munmap(self.stack.ptr, self.stack.len);
    self.stack = &.{};
}

pub fn getContext(self: *Fiber) *Context {
    return &self.context;
}

pub fn getData(self: *const Fiber) ?*anyopaque {
    return self.data;
}

/// Where `rsp` should start for a fresh fiber whose stack is `stack`.
/// Stacks grow down, so start at the top, then:
///   1. align down to 16: the System V ABI wants a 16-byte aligned stack;
///   2. subtract 128: the red zone, 128 bytes below rsp that a function may
///      use without moving rsp (the brief asks us to leave it free);
///   3. subtract 8: a normal `call` pushes an 8-byte return address, so at a
///      function's first instruction (rsp + 8) % 16 == 0. set_context
///      "returns" into the function instead (push rip; ret), leaving rsp
///      exactly here, so we fake that pushed address. Get this wrong and
///      SSE instructions such as `movaps` on the fiber's stack crash.
pub fn initialStackPointer(stack: []u8) usize {
    // Pointers can't be ANDed, so do the maths on the address as an integer.
    var sp: usize = @intFromPtr(stack.ptr) + stack.len;
    sp &= ~@as(usize, 15);
    sp -= 128;
    sp -= 8;
    return sp;
}

const implemented = true;

test "initialStackPointer gives an ABI-correct entry alignment" {
    if (!implemented) return error.SkipZigTest;
    var buf: [4096 + 7]u8 = undefined;
    const sp = initialStackPointer(buf[3..]);
    try std.testing.expectEqual(@as(usize, 8), sp % 16);
    try std.testing.expect(sp <= @intFromPtr(&buf[3]) + 4096 - 128);
}

test "init maps a stack with a guard page and points rip at the trampoline" {
    const T = struct {
        fn body() void {}
        fn tramp() callconv(.c) noreturn {
            unreachable;
        }
    };
    var f = try init(T.body, null, 10_000, T.tramp);
    defer f.deinit();
    const page = std.heap.page_size_min;
    try std.testing.expectEqual(@as(usize, 4 * page), f.stack.len); // 10_000 -> 3 pages, + 1 guard page
    try std.testing.expectEqual(@intFromPtr(&T.tramp), @intFromPtr(f.context.rip));
    const sp = @intFromPtr(f.context.rsp);
    try std.testing.expectEqual(@as(usize, 8), sp % 16);
    try std.testing.expect(sp > @intFromPtr(f.stack.ptr) + page); // above the guard page
    try std.testing.expectEqual(State.ready, f.state);
}
