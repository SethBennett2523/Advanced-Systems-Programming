//! The only place the monitor waits for anything.
//!
//! With `use_fibers = true` a wait parks the current fiber (the reactor
//! resumes it when the fd is ready), so other checks keep running. With
//! `use_fibers = false` (`--once`, and the unit tests) it blocks the thread
//! in poll(2) instead. Everything above this file (net, dns, http_check,
//! systemd, server) is written once and works in both modes.

const std = @import("std");
const linux = std.os.linux;
const fiber = @import("fiber");

/// Set once in main before any I/O.
pub var use_fibers = false;

pub const Interest = fiber.Reactor.Interest;

/// Use as a deadline for "no deadline".
pub const no_deadline: u64 = std.math.maxInt(u64);

pub const WaitError = error{ Timeout, WaitFailed };

/// CLOCK_MONOTONIC nanoseconds.
pub fn nowNs() u64 {
    return fiber.Reactor.nowNs();
}

/// `timeout_ns` from now, saturating.
pub fn deadlineIn(timeout_ns: u64) u64 {
    return nowNs() +| timeout_ns;
}

/// Wall-clock seconds since the epoch (for display only).
pub fn nowUnix() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    return @intCast(ts.sec);
}

/// Wall-clock time as a std.Io.Timestamp (TLS certificate validity checks).
pub fn realtimeNow() std.Io.Timestamp {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    return .{ .nanoseconds = @as(i96, ts.sec) * std.time.ns_per_s + ts.nsec };
}

/// Wait until `fd` is ready for `interest`, or fail with error.Timeout at
/// `deadline_ns` (monotonic). Errors/hangups count as "ready": the next
/// syscall on the fd reports them.
pub fn waitFd(fd: linux.fd_t, interest: Interest, deadline_ns: u64) WaitError!void {
    if (!use_fibers) return pollBlocking(fd, interest, deadline_ns);

    if (deadline_ns == no_deadline) {
        fiber.waitFd(fd, interest) catch return error.WaitFailed;
    } else {
        // Parks until the fd is ready or the deadline passes; the reactor
        // cancels whichever of the two didn't happen.
        fiber.waitFdTimeout(fd, interest, deadline_ns) catch |err| return switch (err) {
            error.Timeout => error.Timeout,
            error.OutOfMemory => error.WaitFailed,
        };
    }
}

fn pollBlocking(fd: linux.fd_t, interest: Interest, deadline_ns: u64) WaitError!void {
    while (true) {
        const timeout_ms: i32 = if (deadline_ns == no_deadline) -1 else blk: {
            const now = nowNs();
            if (now >= deadline_ns) {
                // Past the deadline: ready-right-now still counts.
                if (try pollOnce(fd, interest, 0)) return;
                return error.Timeout;
            }
            // Round up so we never wake just before the deadline and spin.
            const ms = (deadline_ns - now + std.time.ns_per_ms - 1) / std.time.ns_per_ms;
            break :blk @intCast(@min(ms, std.math.maxInt(i32)));
        };
        if (try pollOnce(fd, interest, timeout_ms)) return;
    }
}

/// One poll(2) call. True when the fd is ready (or in error).
fn pollOnce(fd: linux.fd_t, interest: Interest, timeout_ms: i32) WaitError!bool {
    var pfd = [1]linux.pollfd{.{
        .fd = fd,
        .events = switch (interest) {
            .readable => linux.POLL.IN,
            .writable => linux.POLL.OUT,
        },
    }};
    const rc = linux.poll(&pfd, 1, timeout_ms);
    return switch (linux.errno(rc)) {
        .SUCCESS => rc > 0,
        .INTR => false,
        else => error.WaitFailed,
    };
}

/// Sleep for `ns`: parks the fiber, or nanosleeps the thread.
pub fn sleep(ns: u64) void {
    if (use_fibers) {
        fiber.sleep(ns) catch {};
        return;
    }
    var req: linux.timespec = .{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) };
    while (true) {
        var rem: linux.timespec = undefined;
        switch (linux.errno(linux.nanosleep(&req, &rem))) {
            .INTR => req = rem,
            else => return,
        }
    }
}

/// Start `func(ptr)` in a new fiber with a stack of `stack_size` bytes.
pub fn spawnTyped(comptime T: type, comptime func: fn (*T) void, ptr: *T, stack_size: usize) !void {
    try fiber.spawnTypedWithStack(T, func, ptr, stack_size);
}

test "waitFd times out on a silent socket, succeeds once data arrives" {
    var fds: [2]linux.fd_t = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds));
    defer for (fds) |fd| {
        _ = linux.close(fd);
    };

    const t0 = nowNs();
    try std.testing.expectError(error.Timeout, waitFd(fds[0], .readable, deadlineIn(20 * std.time.ns_per_ms)));
    try std.testing.expect(nowNs() - t0 >= 20 * std.time.ns_per_ms);

    try waitFd(fds[1], .writable, deadlineIn(std.time.ns_per_s));
    _ = linux.write(fds[1], "x", 1);
    try waitFd(fds[0], .readable, deadlineIn(std.time.ns_per_s));
    // Already ready: succeeds even with an expired deadline.
    try waitFd(fds[0], .readable, 0);
}

test "sleep" {
    const t0 = nowNs();
    sleep(5 * std.time.ns_per_ms);
    try std.testing.expect(nowNs() - t0 >= 5 * std.time.ns_per_ms);
}

test "waitFd and sleep park fibers when use_fibers is set" {
    fiber.init(std.testing.allocator);
    defer fiber.deinit();
    use_fibers = true;
    defer use_fibers = false;

    const T = struct {
        fds: [2]linux.fd_t,
        timed_out: bool = false,
        got: bool = false,
        fn waiter(t: *@This()) void {
            waitFd(t.fds[0], .readable, deadlineIn(15 * std.time.ns_per_ms)) catch |err| {
                t.timed_out = err == error.Timeout;
            };
            waitFd(t.fds[0], .readable, deadlineIn(std.time.ns_per_s)) catch return;
            t.got = true;
        }
        fn sender(t: *@This()) void {
            sleep(30 * std.time.ns_per_ms);
            _ = linux.write(t.fds[1], "x", 1);
        }
    };
    var t: T = .{ .fds = undefined };
    try std.testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &t.fds));
    defer for (t.fds) |fd| {
        _ = linux.close(fd);
    };
    try spawnTyped(T, T.waiter, &t, 64 * 1024);
    try spawnTyped(T, T.sender, &t, 64 * 1024);
    fiber.doIt();
    try std.testing.expect(t.timed_out);
    try std.testing.expect(t.got);
}
