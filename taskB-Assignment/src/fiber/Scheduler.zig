//! Round-robin, cooperative scheduler.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ctx = @import("context.zig");
const Fiber = @import("Fiber.zig");
const Deque = @import("Deque.zig").Deque;
const Reactor = @import("Reactor.zig");
const fiber_root = @import("root.zig");

const Scheduler = @This();

gpa: Allocator,
/// Fibers ready to run, FIFO.
queue: Deque(*Fiber) = .empty,
/// Where `doIt` is parked while a fiber runs. Fibers switch back to this.
context: ctx.Context = .{},
/// The fiber currently running, null while inside the scheduler loop.
current: ?*Fiber = null,
/// Fibers waiting on fds or timers (Milestone M4).
reactor: Reactor,

pub fn init(gpa: Allocator) Scheduler {
    return .{ .gpa = gpa, .reactor = Reactor.init(gpa) };
}

pub fn deinit(self: *Scheduler) void {
    self.queue.deinit(self.gpa);
    self.reactor.deinit();
}

/// Queue a fiber the caller owns (the brief's `s.spawn(&f1)`).
pub fn spawnFiber(self: *Scheduler, f: *Fiber) Allocator.Error!void {
    f.state = .ready;
    try self.queue.pushBack(self.gpa, f);
}

/// Allocate and queue a new fiber (the brief's `spawn(func, data)`) with a
/// stack of `stack_size` bytes. The scheduler owns it and frees it once it
/// has finished. Safe to call from inside a running fiber: it only pushes
/// onto the queue.
pub fn spawn(self: *Scheduler, func: Fiber.EntryFn, data: ?*anyopaque, stack_size: usize) !void {
    const f = try self.gpa.create(Fiber);
    errdefer self.gpa.destroy(f);
    f.* = try Fiber.init(func, data, stack_size, fiber_root.trampoline);
    errdefer f.deinit();
    f.owned = true;
    try self.spawnFiber(f);
}

/// Run until every fiber has finished. Calling this from inside a fiber is
/// undefined (asserted).
/// Runs ready fibers in order; when none are ready but some are waiting
/// (on an fd or a timer), blocks in the reactor until one can go on.
/// Returns only when nothing is ready and nothing is waiting.
pub fn doIt(self: *Scheduler) void {
    std.debug.assert(self.current == null);
    while (true) {
        if (self.queue.popFront()) |f| {
            self.run(f);
        } else if (self.reactor.hasWaiters()) {
            self.reactor.pollOnce(self, wakeFromReactor);
        } else {
            return;
        }
    }
}

fn wakeFromReactor(self: *Scheduler, f: *Fiber) void {
    self.wake(f) catch @panic("out of memory waking a fiber");
}

/// Switch to `f` until it yields, exits or parks, then tidy up after it.
fn run(self: *Scheduler, f: *Fiber) void {
    self.current = f;
    f.state = .running;
    // Saves where we are into self.context and jumps into the fiber. We come
    // back here when the fiber switches to self.context (yield/exit/park).
    ctx.swap_context(&self.context, &f.context);
    self.current = null;

    // We're on the scheduler's own stack again, so freeing the fiber's
    // stack is safe now. (A fiber can't free the stack it is running on.)
    if (f.state == .done and f.owned) {
        f.deinit();
        self.gpa.destroy(f);
    }
}

/// End the current fiber and return to the scheduler.
pub fn fiberExit(self: *Scheduler) noreturn {
    const f = self.current orelse @panic("fiberExit called outside a fiber");
    f.state = .done;
    // set_context, not swap_context: nothing will ever switch back to this
    // fiber, so there's no point saving where it is.
    ctx.set_context(&self.context);
}

/// Give up the CPU; resume after other ready fibers have had a turn.
/// Outside a fiber it does nothing.
pub fn yield(self: *Scheduler) void {
    const f = self.current orelse return;
    // Back of the queue: everyone already waiting runs before we do again.
    // If the queue can't grow (out of memory) just keep running: skipping a
    // yield is harmless, losing the fiber would not be.
    self.queue.pushBack(self.gpa, f) catch return;
    f.state = .ready;
    // Save our place in f.context and switch to the scheduler loop. When
    // doIt pops f again, swap_context "returns" here and the fiber goes on.
    ctx.swap_context(&f.context, &self.context);
}

/// Switch back to the scheduler WITHOUT re-queuing. Something (the reactor)
/// must later call `wake` or the fiber sleeps forever. Used by Reactor.
pub fn park(self: *Scheduler) void {
    const f = self.current orelse @panic("park called outside a fiber");
    f.state = .waiting;
    ctx.swap_context(&f.context, &self.context);
    // Back here once the reactor has woken us and doIt has run us again.
}

/// Make a parked fiber runnable again.
pub fn wake(self: *Scheduler, f: *Fiber) Allocator.Error!void {
    try self.spawnFiber(f);
}

pub fn getData(self: *const Scheduler) ?*anyopaque {
    return if (self.current) |f| f.getData() else null;
}

const testing = std.testing;

/// Each test fiber appends one character to this log through getData.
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

fn logFiber(comptime c: u8) fn () void {
    return struct {
        fn body() void {
            fiber_root.getDataAs(Log).?.add(c);
        }
    }.body;
}

test "fibers run in spawn order (Task 2)" {
    fiber_root.init(testing.allocator); // testing.allocator fails the test on a leak
    defer fiber_root.deinit();
    var log: Log = .{};
    try fiber_root.spawn(logFiber('1'), &log);
    try fiber_root.spawn(logFiber('2'), &log);
    fiber_root.doIt();
    try testing.expectEqualStrings("12", log.get());
    try testing.expect(fiber_root.s.queue.isEmpty());
}

test "a fiber can spawn another, and an explicit fiberExit ends it" {
    fiber_root.init(testing.allocator);
    defer fiber_root.deinit();
    const T = struct {
        fn parent() void {
            const log = fiber_root.getDataAs(Log).?;
            log.add('p');
            fiber_root.spawn(logFiber('c'), log) catch unreachable;
            fiber_root.fiberExit();
            log.add('!'); // never runs
        }
    };
    var log: Log = .{};
    try fiber_root.spawn(T.parent, &log);
    try fiber_root.spawn(logFiber('q'), &log);
    fiber_root.doIt();
    // The child goes to the back of the queue, after 'q'.
    try testing.expectEqualStrings("pqc", log.get());
}

test "a caller-owned fiber via spawnFiber is not freed by the scheduler" {
    fiber_root.init(testing.allocator);
    defer fiber_root.deinit();
    var log: Log = .{};
    var f = try Fiber.init(logFiber('x'), &log, Fiber.default_stack_size, fiber_root.trampoline);
    defer f.deinit();
    try fiber_root.s.spawnFiber(&f);
    fiber_root.doIt();
    try testing.expectEqualStrings("x", log.get());
    try testing.expectEqual(Fiber.State.done, f.state);
}

test "getData outside a fiber is null" {
    fiber_root.init(testing.allocator);
    defer fiber_root.deinit();
    try testing.expectEqual(@as(?*anyopaque, null), fiber_root.getData());
}

test "yield interleaves fibers (Task 3)" {
    fiber_root.init(testing.allocator);
    defer fiber_root.deinit();
    const T = struct {
        fn first() void {
            const log = fiber_root.getDataAs(Log).?;
            log.add('a');
            fiber_root.yield();
            log.add('c');
            fiber_root.yield();
            log.add('e');
        }
        fn second() void {
            const log = fiber_root.getDataAs(Log).?;
            log.add('b');
            fiber_root.yield();
            log.add('d');
        }
    };
    var log: Log = .{};
    try fiber_root.spawn(T.first, &log);
    try fiber_root.spawn(T.second, &log);
    fiber_root.doIt();
    try testing.expectEqualStrings("abcde", log.get());
}

test "yield with nobody else ready just continues, and outside a fiber does nothing" {
    fiber_root.init(testing.allocator);
    defer fiber_root.deinit();
    fiber_root.yield(); // not in a fiber: no-op
    var log: Log = .{};
    try fiber_root.spawn(struct {
        fn body() void {
            const l = fiber_root.getDataAs(Log).?;
            for ("xyz") |c| {
                l.add(c);
                fiber_root.yield();
            }
        }
    }.body, &log);
    fiber_root.doIt();
    try testing.expectEqualStrings("xyz", log.get());
}
