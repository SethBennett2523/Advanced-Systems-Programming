//! Shared monitor state. Only ever touched from fibers on one thread, so
//! no locking is needed: a fiber can't be interrupted mid-update.

const std = @import("std");
const config = @import("config.zig");
const HistoryFn = @import("History.zig").History;
const systemd = @import("systemd.zig");

pub const history_len = config.max_history;
pub const History = HistoryFn(history_len);
pub const Sample = @import("History.zig").Sample;

pub const Monitor = struct {
    target: config.Target,
    label_buf: [256]u8 = undefined,
    /// Points into `label_buf`, so a Monitor must not be copied after init.
    label: []const u8 = "",
    history: History = .{},
    /// Latest systemd detail, for systemd targets.
    unit: ?systemd.UnitStatus = null,
};

pub const App = struct {
    options: config.Options,
    monitors: []Monitor,

    /// One Monitor per target, labels filled in. Monitors live in `arena`
    /// for the whole run (their addresses are handed to fibers).
    pub fn init(arena: std.mem.Allocator, options: config.Options, targets: []const config.Target) !App {
        const monitors = try arena.alloc(Monitor, targets.len);
        for (monitors, targets) |*m, t| {
            m.* = .{ .target = t };
            m.label = t.label(&m.label_buf);
        }
        return .{ .options = options, .monitors = monitors };
    }
};

test "App.init fills labels" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const targets = try config.parseFile(arena.allocator(), "github.com\nsystemd:sshd\n", null);
    const app = try App.init(arena.allocator(), .{}, targets);
    try std.testing.expectEqualStrings("https://github.com/", app.monitors[0].label);
    try std.testing.expectEqualStrings("systemd:sshd.service", app.monitors[1].label);
}
