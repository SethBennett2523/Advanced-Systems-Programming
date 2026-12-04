//! systemd unit status. Two backends:
//!   * systemctl (default): fork/exec `systemctl show`, read its stdout through
//!     a non-blocking pipe in the fiber. No headers or libraries needed.
//!   * sd-bus (-Dsdbus=true): query org.freedesktop.systemd1 over D-Bus with
//!     libsystemd, declared below by hand (C interop without @cImport, so no
//!     systemd headers are needed to build).

const std = @import("std");
const build_options = @import("build_options");
const History = @import("History.zig");
const io = @import("io.zig");
const config = @import("config.zig");

/// The system manager or the user's own (`systemctl --user`).
pub const Scope = config.SystemdTarget.Scope;

pub const UnitStatus = struct {
    /// active, inactive, failed, activating, deactivating, reloading
    active_state: Field = .{},
    /// running, exited, dead, ...
    sub_state: Field = .{},
    /// "success", "exit-code", "signal", ...
    result: Field = .{},
    main_pid: u32 = 0,
    n_restarts: u32 = 0,
    memory_bytes: ?u64 = null,
    cpu_ns: ?u64 = null,
    /// CLOCK_MONOTONIC microseconds (time since boot) when the unit last
    /// became active; null if it never has. Compare with the monotonic clock
    /// to get the unit's uptime.
    active_enter_mono_us: ?u64 = null,

    /// Small inline string so results don't need an allocator.
    pub const Field = struct {
        buf: [32]u8 = undefined,
        len: u8 = 0,
        pub fn set(self: *Field, s: []const u8) void {
            const n: u8 = @intCast(@min(s.len, self.buf.len));
            @memcpy(self.buf[0..n], s[0..n]);
            self.len = n;
        }
        pub fn get(self: *const Field) []const u8 {
            return self.buf[0..self.len];
        }
    };

    pub fn isUp(self: *const UnitStatus) bool {
        return std.mem.eql(u8, self.active_state.get(), "active");
    }
};

pub const Error = error{ SpawnFailed, Timeout, UnitNotFound, Parse, BusFailed };

pub const Backend = enum { systemctl, sdbus };
pub const backend: Backend = if (build_options.sdbus) .sdbus else .systemctl;

/// Must run inside a fiber.
pub fn query(unit: []const u8, scope: Scope, timeout_ns: u64) Error!UnitStatus {
    return switch (backend) {
        .systemctl => querySystemctl(unit, scope, timeout_ns),
        .sdbus => querySdBus(unit, scope, timeout_ns),
    };
}

pub const properties = "LoadState,ActiveState,SubState,Result,MainPID,NRestarts,MemoryCurrent,CPUUsageNSec,ActiveEnterTimestampMonotonic";

/// Where systemctl may live: NixOS first, then the FHS locations.
/// Absolute paths, because execve doesn't search PATH.
const systemctl_paths = [_][*:0]const u8{
    "/run/current-system/sw/bin/systemctl",
    "/usr/bin/systemctl",
    "/bin/systemctl",
};

/// Exit code the child uses when no systemctl could be exec'd.
const exit_exec_failed = 127;

/// `systemctl show UNIT -p ...` in a child process, its stdout read through
/// a non-blocking pipe with io.waitFd (so a fiber parks instead of blocking).
fn querySystemctl(unit: []const u8, scope: Scope, timeout_ns: u64) Error!UnitStatus {
    const linux = std.os.linux;
    const deadline = io.deadlineIn(timeout_ns);

    // Everything the child needs is prepared before fork: after fork only
    // plain syscalls are safe (no allocation, no locks).
    var unit_z: [256:0]u8 = undefined;
    if (unit.len >= unit_z.len) return error.UnitNotFound;
    @memcpy(unit_z[0..unit.len], unit);
    unit_z[unit.len] = 0;
    const system_argv = [_:null]?[*:0]const u8{ "systemctl", "show", &unit_z, "-p", properties, "--no-pager" };
    const user_argv = [_:null]?[*:0]const u8{ "systemctl", "--user", "show", &unit_z, "-p", properties, "--no-pager" };
    const argv: [*:null]const ?[*:0]const u8 = switch (scope) {
        .system => &system_argv,
        .user => &user_argv,
    };
    // LC_ALL=C so values are never localised. `systemctl --user` finds the
    // user's manager through XDG_RUNTIME_DIR, normally /run/user/<uid>.
    var xdg_buf: [64:0]u8 = undefined;
    const xdg = std.fmt.bufPrintSentinel(&xdg_buf, "XDG_RUNTIME_DIR=/run/user/{d}", .{std.os.linux.getuid()}, 0) catch unreachable;
    const envp = [_:null]?[*:0]const u8{ "LC_ALL=C", xdg.ptr };

    var pipe_fds: [2]linux.fd_t = undefined;
    if (linux.errno(linux.pipe2(&pipe_fds, .{ .NONBLOCK = true, .CLOEXEC = true })) != .SUCCESS) return error.SpawnFailed;
    const read_end = pipe_fds[0];
    defer _ = linux.close(read_end);

    const fork_rc = linux.fork();
    if (linux.errno(fork_rc) != .SUCCESS) {
        _ = linux.close(pipe_fds[1]);
        return error.SpawnFailed;
    }
    const pid: linux.pid_t = @intCast(fork_rc);
    if (pid == 0) {
        // Child: stdout -> pipe (dup2 clears CLOEXEC on the copy), stderr -> /dev/null.
        _ = linux.dup2(pipe_fds[1], 1);
        const devnull = linux.open("/dev/null", .{ .ACCMODE = .WRONLY }, 0);
        if (linux.errno(devnull) == .SUCCESS) _ = linux.dup2(@intCast(devnull), 2);
        for (systemctl_paths) |path| _ = linux.execve(path, argv, &envp);
        linux.exit_group(exit_exec_failed);
    }
    _ = linux.close(pipe_fds[1]); // so we see EOF when the child exits

    var out: [4096]u8 = undefined;
    var len: usize = 0;
    const read_ok = readAllPipe(read_end, &out, &len, deadline);
    if (!read_ok) _ = linux.kill(pid, .KILL); // timed out: don't leave it running

    var status: i32 = 0;
    while (true) {
        switch (linux.errno(linux.wait4(pid, &status, 0, null))) {
            .INTR => continue,
            else => break,
        }
    }
    if (!read_ok) return error.Timeout;
    const ws: u32 = @bitCast(status);
    if (linux.W.IFEXITED(ws) and linux.W.EXITSTATUS(ws) == exit_exec_failed) return error.SpawnFailed;
    // `systemctl show` exits 0 even for unknown units (LoadState=not-found),
    // so a non-zero exit means something else went wrong.
    if (!linux.W.IFEXITED(ws) or linux.W.EXITSTATUS(ws) != 0) return error.SpawnFailed;
    return parseShow(out[0..len]);
}

/// Read until EOF (or the buffer is full). False on timeout or error.
fn readAllPipe(fd: std.os.linux.fd_t, buf: []u8, len: *usize, deadline: u64) bool {
    const linux = std.os.linux;
    while (len.* < buf.len) {
        const rc = linux.read(fd, buf[len.*..].ptr, buf.len - len.*);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return true;
                len.* += rc;
            },
            .INTR => {},
            .AGAIN => io.waitFd(fd, .readable, deadline) catch return false,
            else => return false,
        }
    }
    return true;
}

/// Parse `systemctl show` output: one "Key=Value" per line.
/// "[not set]" values (MemoryCurrent when accounting is off) become null,
/// as does UINT64_MAX, which older systemd prints for "infinity/unknown".
/// Keys we don't know are ignored and missing keys keep their defaults.
/// `LoadState=not-found` means the unit doesn't exist.
pub fn parseShow(text: []const u8) Error!UnitStatus {
    var st: UnitStatus = .{};
    var saw_active_state = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse return error.Parse;
        const key = line[0..eq];
        const value = line[eq + 1 ..];

        const Key = enum { LoadState, ActiveState, SubState, Result, MainPID, NRestarts, MemoryCurrent, CPUUsageNSec, ActiveEnterTimestampMonotonic };
        const k = std.meta.stringToEnum(Key, key) orelse continue;
        switch (k) {
            .LoadState => if (std.mem.eql(u8, value, "not-found")) return error.UnitNotFound,
            .ActiveState => {
                st.active_state.set(value);
                saw_active_state = true;
            },
            .SubState => st.sub_state.set(value),
            .Result => st.result.set(value),
            .MainPID => st.main_pid = (try optionalInt(u32, value)) orelse 0,
            .NRestarts => st.n_restarts = (try optionalInt(u32, value)) orelse 0,
            .MemoryCurrent => st.memory_bytes = try optionalInt(u64, value),
            .CPUUsageNSec => st.cpu_ns = try optionalInt(u64, value),
            // 0 means "never entered the active state".
            .ActiveEnterTimestampMonotonic => st.active_enter_mono_us = switch ((try optionalInt(u64, value)) orelse 0) {
                0 => null,
                else => |us| us,
            },
        }
    }
    // Every unit has an ActiveState, so output without one isn't from `systemctl show`.
    if (!saw_active_state) return error.Parse;
    return st;
}

fn optionalInt(comptime T: type, value: []const u8) Error!?T {
    if (value.len == 0 or std.mem.eql(u8, value, "[not set]")) return null;
    const v = std.fmt.parseInt(T, value, 10) catch return error.Parse;
    if (v == std.math.maxInt(T)) return null;
    return v;
}

// ---- sd-bus (C interop) -------------------------------------------------
// Opaque handles: we only ever hold pointers to them.
const sd_bus = opaque {};
const sd_bus_message = opaque {};
const sd_bus_error = extern struct {
    name: ?[*:0]const u8 = null,
    message: ?[*:0]const u8 = null,
    _need_free: c_int = 0,
};

const c = if (build_options.sdbus) struct {
    extern "systemd" fn sd_bus_open_system(ret: *?*sd_bus) c_int;
    extern "systemd" fn sd_bus_unref(bus: ?*sd_bus) ?*sd_bus;
    extern "systemd" fn sd_bus_get_property_string(
        bus: *sd_bus,
        destination: [*:0]const u8,
        path: [*:0]const u8,
        interface: [*:0]const u8,
        member: [*:0]const u8,
        err: *sd_bus_error,
        ret: *?[*:0]u8,
    ) c_int;
    extern "systemd" fn sd_bus_get_property_trivial(
        bus: *sd_bus,
        destination: [*:0]const u8,
        path: [*:0]const u8,
        interface: [*:0]const u8,
        member: [*:0]const u8,
        err: *sd_bus_error,
        type: u8,
        ret: *anyopaque,
    ) c_int;
    extern "systemd" fn sd_bus_path_encode(prefix: [*:0]const u8, external_id: [*:0]const u8, ret_path: *?[*:0]u8) c_int;
    extern "systemd" fn sd_bus_error_free(e: *sd_bus_error) void;
    extern "c" fn free(p: ?*anyopaque) void;
} else struct {};

fn querySdBus(unit: []const u8, scope: Scope, timeout_ns: u64) Error!UnitStatus {
    if (!build_options.sdbus) unreachable;
    // TODO(M8, stretch): sd_bus_open_system once (cache it);
    // path = sd_bus_path_encode("/org/freedesktop/systemd1/unit", unit);
    // get ActiveState/SubState from org.freedesktop.systemd1.Unit,
    // MainPID/NRestarts/MemoryCurrent from org.freedesktop.systemd1.Service.
    // These calls are blocking but local and fast; for full marks use
    // sd_bus_get_fd + waitFd and the async sd_bus_call_method_async.
    _ = c;
    _ = scope;
    _ = unit;
    _ = timeout_ns;
    return error.BusFailed;
}

const implemented = true;

test "parseShow reads systemctl output" {
    if (!implemented) return error.SkipZigTest;
    const st = try parseShow(
        \\ActiveState=active
        \\SubState=running
        \\Result=success
        \\MainPID=812
        \\NRestarts=0
        \\MemoryCurrent=[not set]
        \\CPUUsageNSec=123456789
        \\
    );
    try std.testing.expect(st.isUp());
    try std.testing.expectEqual(@as(u32, 812), st.main_pid);
    try std.testing.expectEqual(@as(?u64, null), st.memory_bytes);
}

test "parseShow handles missing keys, timestamps and not-found units" {
    const st = try parseShow("ActiveState=failed\r\nSubState=failed\r\nResult=exit-code\r\n" ++
        "ActiveEnterTimestampMonotonic=0\r\nMemoryCurrent=18446744073709551615\r\nSomeNewKey=x=y\r\n");
    try std.testing.expect(!st.isUp());
    try std.testing.expectEqualStrings("exit-code", st.result.get());
    try std.testing.expectEqual(@as(u32, 0), st.main_pid);
    try std.testing.expectEqual(@as(?u64, null), st.memory_bytes);
    try std.testing.expectEqual(@as(?u64, null), st.cpu_ns);
    try std.testing.expectEqual(@as(?u64, null), st.active_enter_mono_us);

    const up = try parseShow("ActiveState=active\nActiveEnterTimestampMonotonic=5123456\nMemoryCurrent=1048576\n");
    try std.testing.expectEqual(@as(?u64, 5123456), up.active_enter_mono_us);
    try std.testing.expectEqual(@as(?u64, 1048576), up.memory_bytes);

    try std.testing.expectError(error.UnitNotFound, parseShow("LoadState=not-found\nActiveState=inactive\n"));
    try std.testing.expectError(error.Parse, parseShow("MainPID=12\n"));
    try std.testing.expectError(error.Parse, parseShow("ActiveState=active\nMainPID=twelve\n"));
    try std.testing.expectError(error.Parse, parseShow("not a key value line\n"));
}

test "query a real unit through systemctl" {
    // Needs a systemd host; skip quietly elsewhere (containers, csctcloud without systemctl).
    const st = query("systemd-journald.service", .system, 5 * std.time.ns_per_s) catch |err| switch (err) {
        error.SpawnFailed => return error.SkipZigTest,
        else => return err,
    };
    try std.testing.expect(st.active_state.len > 0);
    try std.testing.expectError(error.UnitNotFound, query("fibrewatch-does-not-exist.service", .system, 5 * std.time.ns_per_s));
}
