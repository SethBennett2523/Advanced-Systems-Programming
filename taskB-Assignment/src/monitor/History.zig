//! Results for one target, newest last, in a fixed-size ring
//! (the green/red bar on the status page).

const std = @import("std");

pub const Sample = struct {
    /// Wall-clock seconds since the epoch, for display.
    at_unix: i64,
    up: bool,
    latency_ns: u64,
    /// HTTP status, or null for systemd / connection failures.
    status: ?u16 = null,
    /// Short reason when down ("timeout", "dns", "inactive", ...). Static strings only.
    reason: []const u8 = "",
};

/// `N` is the number of samples kept (comptime, so no allocation).
pub fn History(comptime N: usize) type {
    if (N == 0) @compileError("History needs room for at least one sample");
    return struct {
        const Self = @This();
        pub const capacity = N;

        samples: [N]Sample = undefined,
        /// Index the next sample goes into.
        next: usize = 0,
        len: usize = 0,

        /// Add a sample, overwriting the oldest once full.
        pub fn push(self: *Self, s: Sample) void {
            self.samples[self.next] = s;
            self.next = (self.next + 1) % N;
            if (self.len < N) self.len += 1;
        }

        /// The i-th sample, oldest first (0 <= i < len).
        pub fn get(self: *const Self, i: usize) Sample {
            std.debug.assert(i < self.len);
            // The oldest sample sits `len` slots behind `next` (mod N).
            return self.samples[(self.next + N - self.len + i) % N];
        }

        /// Oldest -> newest. Takes a callback so we don't allocate.
        pub fn forEach(self: *const Self, ctx: anytype, comptime f: fn (@TypeOf(ctx), Sample) void) void {
            for (0..self.len) |i| f(ctx, self.get(i));
        }

        pub fn latest(self: *const Self) ?Sample {
            if (self.len == 0) return null;
            return self.get(self.len - 1);
        }

        /// Percentage of samples that were up, 0..100. Null when empty.
        pub fn uptimePercent(self: *const Self) ?f64 {
            if (self.len == 0) return null;
            var up: usize = 0;
            for (0..self.len) |i| {
                if (self.get(i).up) up += 1;
            }
            return @as(f64, @floatFromInt(up)) * 100.0 / @as(f64, @floatFromInt(self.len));
        }

        /// Mean latency of the `up` samples (a timeout's latency would just
        /// measure the timeout). Null when nothing was up.
        pub fn avgLatencyNs(self: *const Self) ?u64 {
            var sum: u128 = 0;
            var count: u64 = 0;
            for (0..self.len) |i| {
                const s = self.get(i);
                if (!s.up) continue;
                sum += s.latency_ns;
                count += 1;
            }
            if (count == 0) return null;
            return @intCast(sum / count);
        }
    };
}

const testing = std.testing;
const implemented = true;

test "ring keeps the newest N and computes uptime" {
    if (!implemented) return error.SkipZigTest;
    var h: History(4) = .{};
    for (0..6) |i| h.push(.{ .at_unix = @intCast(i), .up = i % 2 == 0, .latency_ns = 10 });
    try testing.expectEqual(@as(usize, 4), h.len);
    try testing.expectEqual(@as(i64, 5), h.latest().?.at_unix);
    try testing.expectEqual(@as(?f64, 50.0), h.uptimePercent());
}

test "empty history" {
    const h: History(3) = .{};
    try testing.expectEqual(@as(?Sample, null), h.latest());
    try testing.expectEqual(@as(?f64, null), h.uptimePercent());
    try testing.expectEqual(@as(?u64, null), h.avgLatencyNs());
}

test "forEach goes oldest to newest across the wrap-around" {
    var h: History(4) = .{};
    for (0..7) |i| h.push(.{ .at_unix = @intCast(i), .up = true, .latency_ns = 0 });

    const Collect = struct {
        seen: [8]i64 = undefined,
        n: usize = 0,
        fn add(self: *@This(), s: Sample) void {
            self.seen[self.n] = s.at_unix;
            self.n += 1;
        }
    };
    var c: Collect = .{};
    h.forEach(&c, Collect.add);
    try testing.expectEqualSlices(i64, &.{ 3, 4, 5, 6 }, c.seen[0..c.n]);
}

test "partially filled history starts at index 0" {
    var h: History(5) = .{};
    h.push(.{ .at_unix = 10, .up = true, .latency_ns = 0 });
    h.push(.{ .at_unix = 11, .up = false, .latency_ns = 0 });
    try testing.expectEqual(@as(i64, 10), h.get(0).at_unix);
    try testing.expectEqual(@as(i64, 11), h.latest().?.at_unix);
}

test "avgLatencyNs only counts up samples" {
    var h: History(4) = .{};
    h.push(.{ .at_unix = 0, .up = true, .latency_ns = 100 });
    h.push(.{ .at_unix = 1, .up = false, .latency_ns = 10_000_000_000 });
    h.push(.{ .at_unix = 2, .up = true, .latency_ns = 300 });
    try testing.expectEqual(@as(?u64, 200), h.avgLatencyNs());

    var down: History(2) = .{};
    down.push(.{ .at_unix = 0, .up = false, .latency_ns = 5 });
    try testing.expectEqual(@as(?u64, null), down.avgLatencyNs());
    try testing.expectEqual(@as(?f64, 0.0), down.uptimePercent());
}
