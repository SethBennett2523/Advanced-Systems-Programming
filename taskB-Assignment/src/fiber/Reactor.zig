//! Turns "this fiber wants to wait" into one poll(2) call for all fibers.
//! Fibers never block the thread: they register interest, `park`, and the
//! scheduler calls `pollOnce` when the run queue is empty.

const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const Fiber = @import("Fiber.zig");

const Reactor = @This();

pub const Interest = enum { readable, writable };

pub const FdWaiter = struct {
    fd: linux.fd_t,
    interest: Interest,
    fiber: *Fiber,
};

pub const Timer = struct {
    /// CLOCK_MONOTONIC nanoseconds.
    deadline_ns: u64,
    fiber: *Fiber,
};

gpa: Allocator,
fd_waiters: std.ArrayList(FdWaiter) = .empty,
/// TODO(M4): a min-heap (std.PriorityQueue)
timers: std.ArrayList(Timer) = .empty,

pub fn init(gpa: Allocator) Reactor {
    return .{ .gpa = gpa };
}

pub fn deinit(self: *Reactor) void {
    self.fd_waiters.deinit(self.gpa);
    self.timers.deinit(self.gpa);
}

pub fn hasWaiters(self: *const Reactor) bool {
    return self.fd_waiters.items.len != 0 or self.timers.items.len != 0;
}

/// Monotonic clock in nanoseconds.
pub fn nowNs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Register `fiber` to wake when `fd` is ready. Caller then parks.
pub fn addFd(self: *Reactor, fd: linux.fd_t, interest: Interest, fiber: *Fiber) Allocator.Error!void {
    try self.fd_waiters.append(self.gpa, .{ .fd = fd, .interest = interest, .fiber = fiber });
}

/// Register `fiber` to wake at `deadline_ns`. Caller then parks.
pub fn addTimer(self: *Reactor, deadline_ns: u64, fiber: *Fiber) Allocator.Error!void {
    try self.timers.append(self.gpa, .{ .deadline_ns = deadline_ns, .fiber = fiber });
}

/// Block in poll(2) until at least one fd is ready or the nearest timer
/// expires; hand every woken fiber to `wake`.
pub fn pollOnce(self: *Reactor, context: anytype, comptime wake: fn (@TypeOf(context), *Fiber) void) void {
    // TODO(M4):
    //   timeout = nearest deadline - now (or -1 if no timers)
    //   build []linux.pollfd from fd_waiters, call linux.poll
    //   remove + wake every ready fd waiter and every expired timer
    _ = self;
    _ = wake;
    @panic("TODO: Reactor.pollOnce");
}

const implemented = false;

test "timers wake in deadline order" {
    if (!implemented) return error.SkipZigTest;
    // TODO: 3 fibers sleep 30/10/20 ms and log their id; expect "213"
}
