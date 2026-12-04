//! Task 3: producer/consumer sharing a bounded buffer through get_data + yield.
//!
//! The producer puts 10 numbers into a 4-slot ring; the consumer takes them
//! out. Whoever can't make progress (buffer full / empty) yields so the
//! other runs. One thread, no locks: a fiber only loses the CPU when it calls
//! yield, so nothing can change the buffer between our check and our update.
//! Expected output (deterministic, since scheduling is cooperative):
//!   produced 0..3, consumed 0..3, produced 4..7, consumed 4..7,
//!   produced 8..9, consumed 8..9, done

const std = @import("std");
const fiber = @import("fiber");

const Shared = struct {
    buf: [4]u32 = undefined,
    head: usize = 0,
    len: usize = 0,
    done: bool = false,

    fn full(self: *const Shared) bool {
        return self.len == self.buf.len;
    }
    fn put(self: *Shared, v: u32) void {
        self.buf[(self.head + self.len) % self.buf.len] = v;
        self.len += 1;
    }
    fn take(self: *Shared) u32 {
        const v = self.buf[self.head];
        self.head = (self.head + 1) % self.buf.len;
        self.len -= 1;
        return v;
    }
};

fn producer(sh: *Shared) void {
    for (0..10) |i| {
        while (sh.full()) fiber.yield(); // wait for the consumer to make room
        sh.put(@intCast(i));
        std.debug.print("produced {d}\n", .{i});
    }
    sh.done = true;
}

fn consumer(sh: *Shared) void {
    while (true) {
        while (sh.len == 0) {
            if (sh.done) {
                std.debug.print("done\n", .{});
                return; // returning is fine: the trampoline calls fiberExit
            }
            fiber.yield(); // wait for the producer
        }
        std.debug.print("consumed {d}\n", .{sh.take()});
    }
}

pub fn main() !void {
    fiber.init(std.heap.page_allocator);
    defer fiber.deinit();
    var shared: Shared = .{};
    // spawnTyped hands each fiber a typed *Shared (get_data with the cast
    // generated at compile time).
    try fiber.spawnTyped(Shared, producer, &shared);
    try fiber.spawnTyped(Shared, consumer, &shared);
    fiber.doIt();
}
