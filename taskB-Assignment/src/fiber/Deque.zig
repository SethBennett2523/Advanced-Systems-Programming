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

        /// `i` steps after `head`, wrapped around the end of `buf`.
        /// `buf.len` is a power of two, so `& (len - 1)` is the same as `% len`.
        fn index(self: *const Self, i: usize) usize {
            return (self.head + i) & (self.buf.len - 1);
        }

        /// Add at the back (the run queue's normal case: FIFO).
        pub fn pushBack(self: *Self, gpa: Allocator, item: T) Allocator.Error!void {
            if (self.len == self.buf.len) try self.grow(gpa);
            self.buf[self.index(self.len)] = item;
            self.len += 1;
        }

        /// Add at the front.
        pub fn pushFront(self: *Self, gpa: Allocator, item: T) Allocator.Error!void {
            if (self.len == self.buf.len) try self.grow(gpa);
            // One step back from head: + (len - 1) is "minus one" modulo len.
            self.head = self.index(self.buf.len - 1);
            self.buf[self.head] = item;
            self.len += 1;
        }

        /// Remove from the front; null when empty.
        pub fn popFront(self: *Self) ?T {
            if (self.len == 0) return null;
            const item = self.buf[self.head];
            self.head = self.index(1);
            self.len -= 1;
            return item;
        }

        /// Remove from the back; null when empty.
        pub fn popBack(self: *Self) ?T {
            if (self.len == 0) return null;
            self.len -= 1;
            return self.buf[self.index(self.len)];
        }

        /// Double the capacity (4 the first time), copying the elements in
        /// order so the front ends up at index 0 again.
        fn grow(self: *Self, gpa: Allocator) Allocator.Error!void {
            const new_cap = @max(4, self.buf.len * 2);
            const new_buf = try gpa.alloc(T, new_cap);
            // The live elements may wrap: [head..end) then [0..rest).
            const first = @min(self.len, self.buf.len - self.head);
            @memcpy(new_buf[0..first], self.buf[self.head..][0..first]);
            @memcpy(new_buf[first..self.len], self.buf[0 .. self.len - first]);
            if (self.buf.len != 0) gpa.free(self.buf);
            self.buf = new_buf;
            self.head = 0;
        }
    };
}

const testing = std.testing;
const implemented = true;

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

test "Deque works as a stack via pushBack/popBack" {
    var q: Deque(u8) = .empty;
    defer q.deinit(testing.allocator);
    for ("abcdef") |c| try q.pushBack(testing.allocator, c);
    for ("fedcba") |c| try testing.expectEqual(@as(?u8, c), q.popBack());
    try testing.expectEqual(@as(?u8, null), q.popBack());
}
