//! A growable FIFO/LIFO ring buffer, generic over the element type.
//! Used for the scheduler's run queue (`Deque(*Fiber)`).

const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn Deque(comptime T: type) type {
    return struct {
        const Self = @This();

        /// Backing storage; capacity is `buf.len`. Keep it a power of two so
        /// index wrapping can be `& (buf.len - 1)` instead of `%`.
        buf: []T = &.{},
        /// Index of the front element.
        head: usize = 0,
        /// Number of live elements.
        len: usize = 0,

        pub const empty: Self = .{};

        pub fn deinit(self: *Self, gpa: Allocator) void {
            if (self.buf.len != 0) gpa.free(self.buf);
            self.* = undefined;
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.len == 0;
        }

        pub fn pushBack(self: *Self, gpa: Allocator, item: T) Allocator.Error!void {
            // TODO(M2): grow if full, write at (head + len) wrapped, len += 1.
            _ = self;
            _ = gpa;
            _ = item;
            @panic("TODO: Deque.pushBack");
        }

        pub fn pushFront(self: *Self, gpa: Allocator, item: T) Allocator.Error!void {
            // TODO(M2): grow if full, head = (head - 1) wrapped, write, len += 1.
            _ = self;
            _ = gpa;
            _ = item;
            @panic("TODO: Deque.pushFront");
        }

        pub fn popFront(self: *Self) ?T {
            // TODO(M2): return null when empty, else take buf[head], advance head.
            _ = self;
            @panic("TODO: Deque.popFront");
        }

        pub fn popBack(self: *Self) ?T {
            // TODO(M2)
            _ = self;
            @panic("TODO: Deque.popBack");
        }

        fn grow(self: *Self, gpa: Allocator) Allocator.Error!void {
            // TODO(M2): allocate max(4, 2 * cap), copy the elements in order
            // starting at head (two memcpy's when wrapped), reset head = 0.
            _ = self;
            _ = gpa;
            @panic("TODO: Deque.grow");
        }
    };
}

const testing = std.testing;
const implemented = false; // flip to true once the TODOs above are done

test "Deque is FIFO via pushBack/popFront" {
    if (!implemented) return error.SkipZigTest;
    var q: Deque(u32) = .empty;
    defer q.deinit(testing.allocator);
    for (0..10) |i| try q.pushBack(testing.allocator, @intCast(i));
    for (0..10) |i| try testing.expectEqual(@as(?u32, @intCast(i)), q.popFront());
    try testing.expectEqual(@as(?u32, null), q.popFront());
}

test "Deque survives wrap-around while growing" {
    if (!implemented) return error.SkipZigTest;
    var q: Deque(u32) = .empty;
    defer q.deinit(testing.allocator);
    try q.pushBack(testing.allocator, 1);
    try q.pushBack(testing.allocator, 2);
    _ = q.popFront();
    for (3..20) |i| try q.pushBack(testing.allocator, @intCast(i));
    try q.pushFront(testing.allocator, 0);
    try testing.expectEqual(@as(?u32, 0), q.popFront());
    for (2..20) |i| try testing.expectEqual(@as(?u32, @intCast(i)), q.popFront());
    try testing.expect(q.isEmpty());
}
