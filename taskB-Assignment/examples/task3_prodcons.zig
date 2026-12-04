//! Task 3: producer/consumer sharing a buffer through get_data + yield.

const std = @import("std");
const fiber = @import("fiber");

// const Shared = struct { buf: [4]u32, len: usize, done: bool };
// producer: for 0..10: while (full) yield(); push; yield();  then done = true
// consumer: while (!done or len > 0): while (empty and !done) yield(); pop + print
// Use fiber.spawnTyped(Shared, producer, &shared) to avoid casts.

pub fn main() void {
    // TODO: implement
    std.debug.print("task3_prodcons: not implemented yet\n", .{});
}
