//! fibrewatch: a Gatus-style uptime monitor on top of the `fiber` library.
//!
//!   uptime --targets examples/targets.txt --interval 30 --port 8080
//!   uptime --once            # check everything once and print a table

const std = @import("std");
const linux = std.os.linux;
const fiber = @import("fiber");
const config = @import("config.zig");
const state = @import("state.zig");
const http_check = @import("http_check.zig");
const systemd = @import("systemd.zig");
const server = @import("server.zig");
const sys = @import("sys.zig");
const io = @import("io.zig");
const dns = @import("dns.zig");

/// TLS needs room for record buffers (~66 KiB in http_check) and handshake crypto.
const check_stack_size = 256 * 1024;
/// The accept loop only accepts and spawns.
const server_stack_size = 32 * 1024;

/// Refuse silly targets files rather than reading them into memory.
const max_targets_file = 1 << 20;

/// What every check needs besides its target. Set once in main, before
/// any check runs; fiber bodies take no extra parameters, so it's global.
const RunContext = struct {
    options: config.Options,
    tls: http_check.TlsConfig,
};
var run_ctx: RunContext = undefined;

pub fn main(init: std.process.Init.Minimal) !void {
    // Everything allocated at startup lives for the whole run, so one arena
    // (freed by process exit) is all we need for it.
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Short-lived allocations: fiber stacks, server connections, pages.
    const gpa = std.heap.smp_allocator;

    var app = try setup(arena, init.args);

    // Blocking startup work, done before any fiber exists.
    dns.nameserver = dns.systemNameserver();
    // std.Io is only needed for loading the CA bundle and for the TLS
    // client's bundle lock. The single-threaded implementation never starts
    // a thread, which keeps the "no OS threads" rule.
    var threaded: std.Io.Threaded = .init_single_threaded;
    var bundle: std.crypto.Certificate.Bundle = .empty;
    var bundle_lock: std.Io.RwLock = .init;
    run_ctx = .{ .options = app.options, .tls = .{} };
    if (!app.options.insecure) {
        bundle.rescan(gpa, threaded.io(), io.realtimeNow()) catch |err|
            fail(arena, "can't load the system CA certificates ({t}); use --insecure to skip verification\n", .{err});
        run_ctx.tls = .{ .verify = .{ .gpa = gpa, .io = threaded.io(), .lock = &bundle_lock, .bundle = &bundle } };
    }

    if (app.options.once) return runOnce(arena, &app);

    // ---- normal mode: one fiber per target + the status page server ----
    // Needs the fiber runtime (src/fiber, Tasks 1-3 + M4 reactor). While it's
    // still a skeleton the first spawn panics with "TODO: ...".
    io.use_fibers = true;
    var out: std.Io.Writer.Allocating = .init(arena);
    try printTargets(&out.writer, &app);
    try out.writer.print("Status page on http://localhost:{d}/ (JSON at /api/status).\n" ++
        "If this panics with \"TODO: ...\", the fiber runtime isn't finished yet: try --once.\n", .{app.options.port});
    sys.writeAllFd(linux.STDOUT_FILENO, out.written());

    fiber.init(gpa);
    defer fiber.deinit();
    for (app.monitors) |*m| try io.spawnTyped(state.Monitor, checkLoop, m, check_stack_size);

    var srv: server.Server = .{ .gpa = gpa, .app = &app };
    srv.listen(app.options.port) catch |err|
        fail(arena, "can't listen on port {d}: {t}\n", .{ app.options.port, err });
    try io.spawnTyped(server.Server, server.Server.acceptLoop, &srv, server_stack_size);

    fiber.doIt(); // runs forever: every check loops, and so does the server
}

/// --once: every check in turn, without fibers (blocking poll in io.zig), then a table.
fn runOnce(arena: std.mem.Allocator, app: *state.App) !void {
    io.use_fibers = false;
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.print("{s:>3}  {s:<40}  {s:<5}  {s:<26}  {s:>10}  {s}\n", .{ "#", "TARGET", "STATE", "DETAIL", "LATENCY", "REASON" });
    for (app.monitors, 1..) |*m, i| {
        m.history.push(runCheck(m));
        try printResult(&out.writer, i, m);
    }
    sys.writeAllFd(linux.STDOUT_FILENO, out.written());
}

fn printResult(w: *std.Io.Writer, i: usize, m: *const state.Monitor) !void {
    const s = m.history.latest().?;
    var detail_buf: [64]u8 = undefined;
    var dw: std.Io.Writer = .fixed(&detail_buf);
    if (m.unit) |*u| {
        dw.print("{s} ({s})", .{ u.active_state.get(), u.sub_state.get() }) catch {};
        if (u.main_pid != 0) dw.print(" pid {d}", .{u.main_pid}) catch {};
    } else if (s.status) |code| {
        dw.print("HTTP {d}", .{code}) catch {};
    }
    const ms = @as(f64, @floatFromInt(s.latency_ns)) / std.time.ns_per_ms;
    try w.print("{d:>3}  {s:<40}  {s:<5}  {s:<26}  {d:>7.1} ms  {s}\n", .{
        i, m.label, if (s.up) "UP" else "DOWN", dw.buffered(), ms, s.reason,
    });
}

/// One check of one target, as a History sample. Never fails.
fn runCheck(m: *state.Monitor) state.Sample {
    const timeout_ns = @as(u64, run_ctx.options.timeout_s) * std.time.ns_per_s;
    const at = io.nowUnix();
    switch (m.target) {
        .http => |h| return http_check.check(h, timeout_ns, run_ctx.tls).toSample(at),
        .systemd => |u| {
            const t0 = io.nowNs();
            const st = systemd.query(u.unit, timeout_ns);
            const latency = io.nowNs() - t0;
            const unit = st catch |err| {
                m.unit = null;
                return .{ .at_unix = at, .up = false, .latency_ns = latency, .reason = switch (err) {
                    error.UnitNotFound => "not found",
                    error.Timeout => "timeout",
                    error.SpawnFailed => "systemctl failed",
                    error.Parse => "bad output",
                    error.BusFailed => "d-bus failed",
                } };
            };
            m.unit = unit;
            return .{ .at_unix = at, .up = unit.isUp(), .latency_ns = latency, .reason = unitReason(&unit) };
        },
    }
}

/// Static reason text for a unit that isn't active ("" when it is).
fn unitReason(u: *const systemd.UnitStatus) []const u8 {
    if (u.isUp()) return "";
    const states = [_][]const u8{ "failed", "inactive", "activating", "deactivating", "reloading", "maintenance" };
    for (states) |name| if (std.mem.eql(u8, u.active_state.get(), name)) return name;
    return "not active";
}

/// Fiber body for one target: check, record, sleep, repeat. Sleeping
/// `interval - elapsed` keeps checks on a steady beat however long they take.
fn checkLoop(m: *state.Monitor) void {
    const interval_ns = @as(u64, run_ctx.options.interval_s) * std.time.ns_per_s;
    while (true) {
        const t0 = io.nowNs();
        m.history.push(runCheck(m));
        const elapsed = io.nowNs() - t0;
        if (elapsed < interval_ns) io.sleep(interval_ns - elapsed);
    }
}

/// argv + targets file -> App. Prints a message and exits on bad input.
fn setup(arena: std.mem.Allocator, args_in: std.process.Args) !state.App {
    const argv = try args_in.toSlice(arena);
    // parseArgs takes plain slices; [:0]const u8 elements don't coerce in place.
    const args = try arena.alloc([]const u8, argv.len -| 1);
    for (args, argv[1..]) |*dst, src| dst.* = src;

    var diag: config.Diagnostic = .{};
    const options = config.parseArgs(args, &diag) catch |err| switch (err) {
        error.HelpRequested => {
            sys.writeAllFd(linux.STDOUT_FILENO, config.usage);
            std.process.exit(0);
        },
        else => fail(arena, "{s}: {s}\n\n{s}", .{ diag.text, argErrorText(err), config.usage }),
    };

    // NUL-terminated copy for open(2). (allocSentinel + memcpy rather than
    // dupeZ/dupeSentinel, whose name changed between 0.18 dev builds.)
    const path = try arena.allocSentinel(u8, options.targets_path.len, 0);
    @memcpy(path, options.targets_path);
    const contents = sys.readFileAlloc(arena, path, max_targets_file) catch |err|
        fail(arena, "can't read targets file '{s}': {t}\n", .{ path, err });

    const targets = config.parseFile(arena, contents, &diag) catch |err|
        fail(arena, "{s}:{d}: {t}: '{s}'\n", .{ path, diag.line, err, diag.text });
    if (targets.len == 0) fail(arena, "{s}: no targets\n", .{path});

    return state.App.init(arena, options, targets);
}

fn argErrorText(err: config.ArgsError) []const u8 {
    return switch (err) {
        error.UnknownFlag => "unknown flag",
        error.MissingValue => "missing value",
        error.InvalidValue => "invalid value",
        error.HelpRequested => unreachable,
    };
}

fn fail(arena: std.mem.Allocator, comptime fmt: []const u8, args: anytype) noreturn {
    const msg = std.fmt.allocPrint(arena, "uptime: " ++ fmt, args) catch "uptime: out of memory\n";
    sys.writeAllFd(linux.STDERR_FILENO, msg);
    std.process.exit(2);
}

/// The parsed configuration as a table (until the checks themselves exist).
fn printTargets(w: *std.Io.Writer, app: *const state.App) !void {
    const o = app.options;
    try w.print("fibrewatch: {d} targets from {s} (interval {d}s, timeout {d}s, port {d}, history {d}{s}{s})\n\n", .{
        app.monitors.len,             o.targets_path,                       o.interval_s, o.timeout_s, o.port, o.history,
        if (o.once) ", once" else "", if (o.insecure) ", insecure" else "",
    });
    try w.print("{s:>3}  {s:<8}  {s:<40}  {s}\n", .{ "#", "KIND", "TARGET", "DETAIL" });
    for (app.monitors, 1..) |*m, i| {
        try w.print("{d:>3}  {s:<8}  {s:<40}  ", .{ i, @tagName(m.target), m.label });
        switch (m.target) {
            .http => |h| try w.print("{t} host={s} port={d} path={s}\n", .{ h.scheme, h.host, h.port, h.path }),
            .systemd => |s| try w.print("unit={s} via {t}\n", .{ s.unit, systemd.backend }),
        }
    }
    try w.writeAll("\n");
}

test {
    _ = config;
    _ = state;
    _ = http_check;
    _ = systemd;
    _ = server;
    _ = sys;
    _ = @import("io.zig");
    _ = @import("History.zig");
    _ = @import("dns.zig");
    _ = @import("net.zig");
    _ = @import("page.zig");
}

test "printTargets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const targets = try config.parseFile(a, "http://example.org:8080/health\nsystemd:sshd\n", null);
    const app = try state.App.init(a, .{ .targets_path = "t.txt" }, targets);
    var out: std.Io.Writer.Allocating = .init(a);
    try printTargets(&out.writer, &app);
    const text = out.written();
    try std.testing.expect(std.mem.startsWith(u8, text, "fibrewatch: 2 targets from t.txt (interval 30s"));
    try std.testing.expect(std.mem.indexOf(u8, text, "http host=example.org port=8080 path=/health") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "unit=sshd.service via systemctl") != null);
}
