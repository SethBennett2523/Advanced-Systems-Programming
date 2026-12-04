//! fiber: a cooperative, single-threaded fiber runtime.
//!
//! The free functions mirror the brief's C++ API and forward to one global
//! scheduler (`s`), so fiber bodies (plain `fn () void`) can reach it.

const std = @import("std");

pub const context = @import("context.zig");
pub const Fiber = @import("Fiber.zig");
pub const Scheduler = @import("Scheduler.zig");
pub const Reactor = @import("Reactor.zig");
pub const Deque = @import("Deque.zig").Deque;

/// The global scheduler. Global because a fiber body has no parameters, so
/// `fiber_exit`, `yield` and `get_data` need somewhere to find it.
pub var s: Scheduler = undefined;
var initialised = false;

pub fn init(gpa: std.mem.Allocator) void {
    s = Scheduler.init(gpa);
    initialised = true;
}

pub fn deinit() void {
    s.deinit();
    initialised = false;
}

/// Entry point every fiber's `rip` starts at. Calls the user's function,
/// then exits the fiber, so a body that just returns is still safe.
pub fn trampoline() callconv(.c) noreturn {
    const f = s.current orelse unreachable;
    f.func();
    fiberExit();
}

pub fn spawn(func: Fiber.EntryFn, data: ?*anyopaque) !void {
    try s.spawn(func, data, Fiber.default_stack_size);
}

/// Type-safe spawn: `spawnTyped(Counter, countUp, &counter)`. The wrapper
/// is generated at compile time for each (T, func) pair.
pub fn spawnTyped(comptime T: type, comptime func: fn (*T) void, ptr: *T) !void {
    try spawnTypedWithStack(T, func, ptr, Fiber.default_stack_size);
}

/// spawnTyped with an explicit stack size (the monitor's TLS checks need a big one).
pub fn spawnTypedWithStack(comptime T: type, comptime func: fn (*T) void, ptr: *T, stack_size: usize) !void {
    const Wrapper = struct {
        fn entry() void {
            func(getDataAs(T).?);
        }
    };
    try s.spawn(Wrapper.entry, ptr, stack_size);
}

pub fn doIt() void {
    s.doIt();
}

pub fn fiberExit() noreturn {
    s.fiberExit();
}

pub fn yield() void {
    s.yield();
}

pub fn getData() ?*anyopaque {
    return s.getData();
}

// The brief's names for the API (it is given in C++ with snake_case). `spawn`
// and `yield` are already the same; these are the same functions again.
pub const do_it = doIt;
pub const fiber_exit = fiberExit;
pub const get_data = getData;

/// `get_data` cast to the type you passed in.
pub fn getDataAs(comptime T: type) ?*T {
    const p = getData() orelse return null;
    return @ptrCast(@alignCast(p));
}

/// Park the current fiber until `fd` is ready (Milestone M4).
pub fn waitFd(fd: std.os.linux.fd_t, interest: Reactor.Interest) !void {
    try s.reactor.addFd(fd, interest, s.current.?);
    s.park();
}

/// Park the current fiber until `fd` is ready or the monotonic clock
/// reaches `deadline_ns` (Reactor.nowNs), whichever comes first. Both are
/// registered; when one fires the reactor drops the other.
pub fn waitFdTimeout(fd: std.os.linux.fd_t, interest: Reactor.Interest, deadline_ns: u64) error{ Timeout, OutOfMemory }!void {
    const f = s.current.?;
    try s.reactor.addFd(fd, interest, f);
    s.reactor.addTimer(deadline_ns, f) catch |err| {
        s.reactor.removeFiber(f);
        return err;
    };
    s.park();
    if (f.timed_out) return error.Timeout;
}

/// Park the current fiber for at least `ns` nanoseconds (Milestone M4).
pub fn sleep(ns: u64) !void {
    try s.reactor.addTimer(Reactor.nowNs() + ns, s.current.?);
    s.park();
}

test "the brief's snake_case names are the same functions" {
    try std.testing.expect(&do_it == &doIt);
    try std.testing.expect(&fiber_exit == &fiberExit);
    try std.testing.expect(&get_data == &getData);
}

test {
    std.testing.refAllDecls(@This());
    _ = context;
    _ = Fiber;
    _ = Scheduler;
    _ = Reactor;
    _ = @import("Deque.zig");
}
