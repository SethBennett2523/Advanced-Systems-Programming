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
timers: std.ArrayList(Timer) = .empty,
/// Scratch space reused by every pollOnce, so polling doesn't allocate
/// once the lists have grown to their working size.
pollfds: std.ArrayList(linux.pollfd) = .empty,
woken: std.ArrayList(*Fiber) = .empty,

pub fn init(gpa: Allocator) Reactor {
    return .{ .gpa = gpa };
}

pub fn deinit(self: *Reactor) void {
    self.fd_waiters.deinit(self.gpa);
    self.timers.deinit(self.gpa);
    self.pollfds.deinit(self.gpa);
    self.woken.deinit(self.gpa);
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

/// Forget every fd and timer registration of `fiber`. Called when it is
/// woken, so a fiber waiting on "fd or timeout" is woken once, by whichever
/// came first, and the other registration can't wake it again later.
pub fn removeFiber(self: *Reactor, fiber: *Fiber) void {
    var i: usize = 0;
    while (i < self.fd_waiters.items.len) {
        if (self.fd_waiters.items[i].fiber == fiber) _ = self.fd_waiters.swapRemove(i) else i += 1;
    }
    i = 0;
    while (i < self.timers.items.len) {
        if (self.timers.items[i].fiber == fiber) _ = self.timers.swapRemove(i) else i += 1;
    }
}

/// poll(2) timeout in ms: until the nearest timer, -1 (forever) with none.
fn pollTimeoutMs(self: *const Reactor, now: u64) i32 {
    if (self.timers.items.len == 0) return -1;
    var nearest: u64 = std.math.maxInt(u64);
    for (self.timers.items) |t| nearest = @min(nearest, t.deadline_ns);
    if (nearest <= now) return 0;
    const ms = (nearest - now + std.time.ns_per_ms - 1) / std.time.ns_per_ms;
    return @intCast(@min(ms, std.math.maxInt(i32)));
}

fn markWoken(self: *Reactor, fiber: *Fiber, by_timer: bool) void {
    for (self.woken.items) |f| if (f == fiber) return; // already woken this round
    fiber.timed_out = by_timer;
    // Capacity was reserved in pollOnce, so this can't fail.
    self.woken.appendAssumeCapacity(fiber);
}

/// Block in poll(2) until at least one fd is ready or the nearest timer
/// expires; hand every woken fiber to `wake`.
pub fn pollOnce(self: *Reactor, context: anytype, comptime wake: fn (@TypeOf(context), *Fiber) void) void {
    // One pollfd per fd waiter, in the same order, so index i in both
    // lists is the same wait.
    const n = self.fd_waiters.items.len;
    self.pollfds.resize(self.gpa, n) catch @panic("out of memory in Reactor.pollOnce");
    for (self.fd_waiters.items, self.pollfds.items) |w, *p| {
        p.* = .{ .fd = w.fd, .events = switch (w.interest) {
            .readable => linux.POLL.IN,
            .writable => linux.POLL.OUT,
        }, .revents = 0 };
    }
    self.woken.clearRetainingCapacity();
    self.woken.ensureTotalCapacity(self.gpa, n + self.timers.items.len) catch @panic("out of memory in Reactor.pollOnce");

    // The one place the whole program blocks: until an fd is ready or the
    // nearest timer is due. EINTR (a signal) just means "look again".
    const rc = linux.poll(self.pollfds.items.ptr, n, self.pollTimeoutMs(nowNs()));
    if (linux.errno(rc) == .SUCCESS and rc > 0) {
        // revents also reports errors/hangups; the woken fiber's next
        // syscall on the fd tells it what happened.
        for (self.pollfds.items, self.fd_waiters.items) |p, w| {
            if (p.revents != 0) self.markWoken(w.fiber, false);
        }
    }
    const now = nowNs();
    for (self.timers.items) |t| {
        if (t.deadline_ns <= now) self.markWoken(t.fiber, true);
    }

    for (self.woken.items) |f| {
        self.removeFiber(f);
        wake(context, f);
    }
}

// ---- tests ----------------------------------------------------------------
// They drive the reactor through the public fiber API (root.zig), as the
// monitor does.

const testing = std.testing;
const fiber_root = @import("root.zig");

const Log = struct {
    buf: [16]u8 = undefined,
    len: usize = 0,
    fn add(self: *Log, c: u8) void {
        self.buf[self.len] = c;
        self.len += 1;
    }
    fn get(self: *const Log) []const u8 {
        return self.buf[0..self.len];
    }
};

fn sleeper(comptime id: u8, comptime ms: u64) fn () void {
    return struct {
        fn body() void {
            fiber_root.sleep(ms * std.time.ns_per_ms) catch unreachable;
            fiber_root.getDataAs(Log).?.add(id);
        }
    }.body;
}

test "timers wake in deadline order" {
    fiber_root.init(testing.allocator);
    defer fiber_root.deinit();
    var log: Log = .{};
    const t0 = nowNs();
    try fiber_root.spawn(sleeper('1', 30), &log);
    try fiber_root.spawn(sleeper('2', 10), &log);
    try fiber_root.spawn(sleeper('3', 20), &log);
    fiber_root.doIt(); // returns once all three have woken and finished
    try testing.expectEqualStrings("231", log.get());
    // They slept at the same time, not one after another (30 ms, not 60).
    const elapsed = nowNs() - t0;
    try testing.expect(elapsed >= 30 * std.time.ns_per_ms);
    try testing.expect(elapsed < 55 * std.time.ns_per_ms);
}

/// A pipe for the fd tests: [0] read end, [1] write end, both non-blocking.
fn testPipe() ![2]linux.fd_t {
    var fds: [2]linux.fd_t = undefined;
    if (linux.errno(linux.pipe2(&fds, .{ .NONBLOCK = true, .CLOEXEC = true })) != .SUCCESS) return error.PipeFailed;
    return fds;
}

const PipeTest = struct {
    fds: [2]linux.fd_t,
    log: Log = .{},
    result: ?anyerror = null,

    fn reader(t: *PipeTest) void {
        t.log.add('w'); // waiting
        fiber_root.waitFdTimeout(t.fds[0], .readable, nowNs() + std.time.ns_per_s) catch |err| {
            t.result = err;
            return;
        };
        var b: [1]u8 = undefined;
        _ = linux.read(t.fds[0], &b, 1);
        t.log.add(b[0]);
    }
    fn writer(t: *PipeTest) void {
        fiber_root.sleep(5 * std.time.ns_per_ms) catch unreachable;
        t.log.add('s'); // sending
        _ = linux.write(t.fds[1], "x", 1);
    }
};

test "a fiber waiting on a pipe wakes when another fiber writes to it" {
    fiber_root.init(testing.allocator);
    defer fiber_root.deinit();
    var t: PipeTest = .{ .fds = try testPipe() };
    defer for (t.fds) |fd| {
        _ = linux.close(fd);
    };
    const t0 = nowNs();
    try fiber_root.spawnTyped(PipeTest, PipeTest.reader, &t);
    try fiber_root.spawnTyped(PipeTest, PipeTest.writer, &t);
    fiber_root.doIt();
    try testing.expectEqualStrings("wsx", t.log.get());
    try testing.expectEqual(@as(?anyerror, null), t.result);
    // The 1 s timeout was cancelled when the data came, so doIt didn't wait for it.
    try testing.expect(nowNs() - t0 < 500 * std.time.ns_per_ms);
    try testing.expect(!fiber_root.s.reactor.hasWaiters());
}

test "waitFdTimeout times out when nothing arrives" {
    fiber_root.init(testing.allocator);
    defer fiber_root.deinit();
    var t: PipeTest = .{ .fds = try testPipe() };
    defer for (t.fds) |fd| {
        _ = linux.close(fd);
    };
    const T = struct {
        fn body(pt: *PipeTest) void {
            fiber_root.waitFdTimeout(pt.fds[0], .readable, nowNs() + 20 * std.time.ns_per_ms) catch |err| {
                pt.result = err;
            };
        }
    };
    const t0 = nowNs();
    try fiber_root.spawnTyped(PipeTest, T.body, &t);
    fiber_root.doIt();
    try testing.expectEqual(@as(?anyerror, error.Timeout), t.result);
    try testing.expect(nowNs() - t0 >= 20 * std.time.ns_per_ms);
    // The fd registration went with the timer: nothing is left behind.
    try testing.expect(!fiber_root.s.reactor.hasWaiters());
}
