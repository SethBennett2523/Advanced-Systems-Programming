//! Round-robin, cooperative scheduler. One per thread (we only have one).

const std = @import("std");
const Allocator = std.mem.Allocator;
const ctx = @import("context.zig");
const Fiber = @import("Fiber.zig");
const Deque = @import("Deque.zig").Deque;
const Reactor = @import("Reactor.zig");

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

/// Allocate and queue a new fiber (the brief's `spawn(func, data)`).
/// Safe to call from inside a running fiber.
pub fn spawn(self: *Scheduler, func: Fiber.EntryFn, data: ?*anyopaque, stack_size: usize) !void {
    // TODO(M2): create a Fiber on the heap with `owned = true`, then spawnFiber.
    _ = self;
    _ = func;
    _ = data;
    _ = stack_size;
    @panic("TODO: Scheduler.spawn");
}

/// Run until every fiber has finished. Calling this from inside a fiber is
/// undefined (asserted).
pub fn doIt(self: *Scheduler) void {
    std.debug.assert(self.current == null);
    // TODO
    //   pop front -> current -> swap_context(&self.context, &f.context)
    //   back here: free owned+done fibers; if queue empty, poll the reactor.
    @panic("TODO: Scheduler.doIt");
}

/// End the current fiber and return to the scheduler.
pub fn fiberExit(self: *Scheduler) noreturn {
    // TODO(M2): mark current done, set_context(&self.context)
    _ = self;
    @panic("TODO: Scheduler.fiberExit");
}

/// Give up the CPU; resume after other ready fibers have had a turn.
pub fn yield(self: *Scheduler) void {
    // TODO(M3): push current to the back of the queue, swap to the scheduler.
    _ = self;
    @panic("TODO: Scheduler.yield");
}

/// Switch back to the scheduler WITHOUT re-queuing. Something (the reactor)
/// must later call `wake` or the fiber sleeps forever. Used by Reactor.
pub fn park(self: *Scheduler) void {
    // TODO(M4): current.state = .waiting; swap to the scheduler.
    _ = self;
    @panic("TODO: Scheduler.park");
}

/// Make a parked fiber runnable again.
pub fn wake(self: *Scheduler, f: *Fiber) Allocator.Error!void {
    try self.spawnFiber(f);
}

pub fn getData(self: *const Scheduler) ?*anyopaque {
    return if (self.current) |f| f.getData() else null;
}

const implemented = false;

test "fibers run in spawn order (Task 2)" {
    if (!implemented) return error.SkipZigTest;
    // TODO: spawn two fibers that append to a shared log via getData, doIt,
    // expect log == "12".
}

test "yield interleaves fibers (Task 3)" {
    if (!implemented) return error.SkipZigTest;
    // TODO: f1 logs 'a', yields, logs 'c'; f2 logs 'b'. Expect "abc".
}
