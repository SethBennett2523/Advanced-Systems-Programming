//! One HTTP(S) probe: DNS -> TCP connect -> (TLS) -> GET -> status line.

const std = @import("std");
const config = @import("config.zig");
const History = @import("History.zig");
const io = @import("io.zig");
const net = @import("net.zig");
const dns = @import("dns.zig");
const build_options = @import("build_options");

pub const Timings = struct {
    dns_ns: u64 = 0,
    connect_ns: u64 = 0,
    tls_ns: u64 = 0,
    first_byte_ns: u64 = 0,
    total_ns: u64 = 0,
};

pub const Result = struct {
    up: bool,
    status: ?u16 = null,
    timings: Timings = .{},
    /// Static string describing the failure, "" when up.
    reason: []const u8 = "",

    pub fn toSample(self: Result, at_unix: i64) History.Sample {
        return .{ .at_unix = at_unix, .up = self.up, .latency_ns = self.timings.total_ns, .status = self.status, .reason = self.reason };
    }
};

pub const TlsConfig = struct {
    /// Null means --insecure: no certificate chain verification (the
    /// hostname is still sent as SNI and checked against the certificate).
    verify: ?Verify = null,

    /// What std.crypto.tls.Client needs to check a chain against the system
    /// CA bundle. Loaded once at startup in main.
    pub const Verify = struct {
        gpa: std.mem.Allocator,
        io: std.Io,
        lock: *std.Io.RwLock,
        bundle: *std.crypto.Certificate.Bundle,
    };
};

const tls_buf_len = std.crypto.tls.Client.min_buffer_len;

/// Socket and TLS record buffers (~66 KiB). Lives on the caller's stack, so
/// a monitor fiber needs a big stack (main uses 256 KiB).
const Buffers = struct {
    sock_read: [tls_buf_len]u8 = undefined,
    sock_write: [tls_buf_len]u8 = undefined,
    tls_read: [tls_buf_len]u8 = undefined,
    tls_write: [tls_buf_len]u8 = undefined,
};

/// DNS -> connect -> (TLS) -> GET -> status line, all within `timeout_ns`.
/// Never fails: problems become a down Result with a short reason.
/// Waits via io.zig, so it parks when run inside a fiber.
pub fn check(target: config.HttpTarget, timeout_ns: u64, tls: TlsConfig) Result {
    const t0 = io.nowNs();
    var r = probe(target, t0, t0 +| timeout_ns, tls);
    r.timings.total_ns = io.nowNs() - t0;
    return r;
}

/// The steps of `check`; every return path leaves `timings` filled up to
/// the step that was reached (offsets from `t0`).
fn probe(target: config.HttpTarget, t0: u64, deadline: u64, tls: TlsConfig) Result {
    var bufs: Buffers = .{};
    var r: Result = .{ .up = false };

    const ip = dns.resolve(target.host, deadline) catch |err| {
        r.reason = switch (err) {
            error.Timeout => "dns timeout",
            error.NxDomain => "no such host",
            else => "dns",
        };
        return r;
    };
    r.timings.dns_ns = io.nowNs() - t0;

    var sock = net.Socket.connect(ip, target.port, deadline) catch |err| {
        r.reason = switch (err) {
            error.ConnectionRefused => "refused",
            error.Timeout => "timeout",
            error.NetworkUnreachable => "unreachable",
            else => "connect",
        };
        return r;
    };
    defer sock.close();
    r.timings.connect_ns = io.nowNs() - t0;

    var sr: net.SocketReader = .init(&sock, &bufs.sock_read);
    var sw: net.SocketWriter = .init(&sock, &bufs.sock_write);

    var req_buf: [1024]u8 = undefined;
    const req = formatRequest(&req_buf, target) catch {
        r.reason = "url too long";
        return r;
    };

    var line: []const u8 = undefined;
    switch (target.scheme) {
        .http => {
            sw.interface.writeAll(req) catch return ioFailure(&r, sr.err orelse sw.err);
            sw.interface.flush() catch return ioFailure(&r, sw.err);
            line = readStatusLine(&sr.interface) catch return ioFailure(&r, sr.err);
        },
        .https => {
            var entropy: [std.crypto.tls.Client.Options.entropy_len]u8 = undefined;
            _ = std.os.linux.getrandom(&entropy, entropy.len, 0);
            var client = std.crypto.tls.Client.init(&sr.interface, &sw.interface, .{
                .host = .{ .explicit = target.host },
                .ca = if (tls.verify) |v| .{ .bundle = .{ .gpa = v.gpa, .io = v.io, .lock = v.lock, .bundle = v.bundle } } else .no_verification,
                .read_buffer = &bufs.tls_read,
                .write_buffer = &bufs.tls_write,
                .entropy = &entropy,
                .realtime_now = io.realtimeNow(),
                // We only read the status line, never a whole body.
                .allow_truncation_attacks = true,
            }) catch |err| switch (err) {
                error.ReadFailed => return ioFailure(&r, sr.err),
                error.WriteFailed => return ioFailure(&r, sw.err),
                error.CertificateExpired => return fail(&r, "cert expired"),
                error.CertificateHostMismatch => return fail(&r, "cert host mismatch"),
                error.TlsCertificateNotVerified => return fail(&r, "cert not trusted"),
                else => return fail(&r, "tls"),
            };
            r.timings.tls_ns = io.nowNs() - t0;
            // Plaintext goes into the TLS writer; encrypted records into the socket writer.
            client.writer.writeAll(req) catch return ioFailure(&r, sw.err);
            client.writer.flush() catch return ioFailure(&r, sw.err);
            sw.interface.flush() catch return ioFailure(&r, sw.err);
            line = readStatusLine(&client.reader) catch return ioFailure(&r, sr.err);
        },
    }
    r.timings.first_byte_ns = io.nowNs() - t0;

    const status = parseStatusLine(line) orelse return fail(&r, "bad response");
    r.status = status;
    r.up = isUp(status);
    if (!r.up) r.reason = if (status >= 500) "server error" else "client error";
    return r;
}

fn readStatusLine(reader: *std.Io.Reader) ![]const u8 {
    return reader.takeDelimiterExclusive('\n') catch |err| switch (err) {
        error.EndOfStream, error.StreamTooLong => error.BadResponse,
        error.ReadFailed => error.ReadFailed,
    };
}

fn fail(r: *Result, reason: []const u8) Result {
    r.up = false;
    r.reason = reason;
    return r.*;
}

/// A read/write failed; the socket adapters kept the reason.
fn ioFailure(r: *Result, err: ?net.IoError) Result {
    return fail(r, if (err) |e| switch (e) {
        error.Timeout => "timeout",
        error.ConnectionReset => "connection reset",
        error.Unexpected => "io error",
    } else "bad response");
}

/// Write "GET {path} HTTP/1.1\r\nHost: {host}\r\nUser-Agent: fibrewatch\r\nConnection: close\r\n\r\n".
pub fn formatRequest(buf: []u8, target: config.HttpTarget) ![]u8 {
    return std.fmt.bufPrint(buf, "GET {s} HTTP/1.1\r\nHost: {s}\r\nUser-Agent: fibrewatch/0.1\r\nAccept: */*\r\nConnection: close\r\n\r\n", .{ target.path, target.host });
}

/// "HTTP/1.1 301 Moved Permanently" -> 301. Also accepts HTTP/1.0 and a
/// missing reason phrase ("HTTP/1.1 204"). Null for anything else,
/// including codes outside 100..599.
pub fn parseStatusLine(line: []const u8) ?u16 {
    const text = std.mem.trimEnd(u8, line, "\r\n");
    const version_len = "HTTP/1.x ".len;
    if (text.len < version_len + 3) return null;
    if (!std.mem.eql(u8, text[0..5], "HTTP/")) return null;
    if (!std.mem.eql(u8, text[5..8], "1.1") and !std.mem.eql(u8, text[5..8], "1.0")) return null;
    if (text[8] != ' ') return null;

    const code = text[version_len..][0..3];
    // Exactly three digits, then end of line or a space before the reason.
    if (text.len > version_len + 3 and text[version_len + 3] != ' ') return null;
    for (code) |ch| if (!std.ascii.isDigit(ch)) return null;
    const status = std.fmt.parseInt(u16, code, 10) catch return null;
    if (status < 100 or status > 599) return null;
    return status;
}

/// 2xx and 3xx count as up (a redirect means the server answered).
pub fn isUp(status: u16) bool {
    return status >= 200 and status < 400;
}

const implemented = true;

test "parseStatusLine" {
    if (!implemented) return error.SkipZigTest;
    try std.testing.expectEqual(@as(?u16, 301), parseStatusLine("HTTP/1.1 301 Moved Permanently"));
    try std.testing.expectEqual(@as(?u16, null), parseStatusLine("garbage"));
}

test "parseStatusLine edge cases" {
    const t = std.testing;
    try t.expectEqual(@as(?u16, 200), parseStatusLine("HTTP/1.0 200 OK\r\n"));
    try t.expectEqual(@as(?u16, 204), parseStatusLine("HTTP/1.1 204"));
    try t.expectEqual(@as(?u16, 404), parseStatusLine("HTTP/1.1 404 "));
    try t.expectEqual(@as(?u16, null), parseStatusLine("HTTP/2 200"));
    try t.expectEqual(@as(?u16, null), parseStatusLine("HTTP/1.1 2000 OK"));
    try t.expectEqual(@as(?u16, null), parseStatusLine("HTTP/1.1 20 OK"));
    try t.expectEqual(@as(?u16, null), parseStatusLine("HTTP/1.1 600 Nope"));
    try t.expectEqual(@as(?u16, null), parseStatusLine("HTTP/1.1 099 Nope"));
    try t.expectEqual(@as(?u16, null), parseStatusLine("HTTP/1.1 2x0 OK"));
    try t.expectEqual(@as(?u16, null), parseStatusLine("HTTP/1.1  200 OK"));
    try t.expectEqual(@as(?u16, null), parseStatusLine("http/1.1 200 OK"));
    try t.expectEqual(@as(?u16, null), parseStatusLine(""));
}

test "formatRequest" {
    var buf: [256]u8 = undefined;
    const req = try formatRequest(&buf, .{ .scheme = .https, .host = "github.com", .port = 443, .path = "/" });
    try std.testing.expect(std.mem.startsWith(u8, req, "GET / HTTP/1.1\r\nHost: github.com\r\n"));
    try std.testing.expect(std.mem.endsWith(u8, req, "\r\n\r\n"));
}

/// Fork a one-shot HTTP server on loopback that reads the request and
/// replies with `reply` (or closes without a word if empty).
fn fakeHttpServer(comptime reply: []const u8) !struct { pid: std.os.linux.pid_t, port: u16 } {
    const linux = std.os.linux;
    const l = try net.listenLoopback();
    const pid: linux.pid_t = @intCast(linux.fork());
    if (pid == 0) {
        var pfd = [1]linux.pollfd{.{ .fd = l.fd, .events = linux.POLL.IN }};
        if (linux.poll(&pfd, 1, 5000) == 0) linux.exit_group(1);
        const rc = linux.accept4(l.fd, null, null, 0);
        if (linux.errno(rc) != .SUCCESS) linux.exit_group(1);
        const fd: linux.fd_t = @intCast(rc);
        var buf: [2048]u8 = undefined;
        _ = linux.read(fd, &buf, buf.len);
        _ = linux.write(fd, reply.ptr, reply.len);
        _ = linux.close(fd);
        linux.exit_group(0);
    }
    _ = linux.close(l.fd);
    return .{ .pid = pid, .port = l.port };
}

fn reap(pid: std.os.linux.pid_t) void {
    var status: i32 = 0;
    _ = std.os.linux.wait4(pid, &status, 0, null);
}

fn local(port: u16) config.HttpTarget {
    return .{ .scheme = .http, .host = "127.0.0.1", .port = port, .path = "/health" };
}

test "check: plain HTTP against a local server" {
    const srv = try fakeHttpServer("HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n");
    defer reap(srv.pid);
    const r = check(local(srv.port), 3 * std.time.ns_per_s, .{});
    try std.testing.expect(r.up);
    try std.testing.expectEqual(@as(?u16, 204), r.status);
    try std.testing.expect(r.timings.total_ns >= r.timings.first_byte_ns);
    try std.testing.expect(r.timings.first_byte_ns >= r.timings.connect_ns);
}

test "check: 503 is down, garbage is a bad response, closed port is refused" {
    {
        const srv = try fakeHttpServer("HTTP/1.1 503 Service Unavailable\r\n\r\n");
        defer reap(srv.pid);
        const r = check(local(srv.port), 3 * std.time.ns_per_s, .{});
        try std.testing.expect(!r.up);
        try std.testing.expectEqual(@as(?u16, 503), r.status);
        try std.testing.expectEqualStrings("server error", r.reason);
    }
    {
        const srv = try fakeHttpServer("SSH-2.0-OpenSSH_9.9\r\n");
        defer reap(srv.pid);
        const r = check(local(srv.port), 3 * std.time.ns_per_s, .{});
        try std.testing.expectEqualStrings("bad response", r.reason);
    }
    {
        const srv = try fakeHttpServer("");
        defer reap(srv.pid);
        const r = check(local(srv.port), 3 * std.time.ns_per_s, .{});
        try std.testing.expectEqualStrings("bad response", r.reason);
    }
    const l = try net.listenLoopback();
    _ = std.os.linux.close(l.fd);
    try std.testing.expectEqualStrings("refused", check(local(l.port), std.time.ns_per_s, .{}).reason);
}

test "check: a server that never answers times out" {
    const l = try net.listenLoopback(); // accepts (backlog) but never replies
    defer _ = std.os.linux.close(l.fd);
    const r = check(local(l.port), 100 * std.time.ns_per_ms, .{});
    try std.testing.expectEqualStrings("timeout", r.reason);
    try std.testing.expect(r.timings.total_ns >= 100 * std.time.ns_per_ms);
}

test "check: real HTTPS with certificate verification (-Dnet-tests=true)" {
    if (!build_options.net_tests) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init_single_threaded;
    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(gpa);
    try bundle.rescan(gpa, threaded.io(), io.realtimeNow());
    var lock: std.Io.RwLock = .init;
    const verify: TlsConfig = .{ .verify = .{ .gpa = gpa, .io = threaded.io(), .lock = &lock, .bundle = &bundle } };

    const r = check(.{ .scheme = .https, .host = "example.com", .port = 443, .path = "/" }, 10 * std.time.ns_per_s, verify);
    try std.testing.expect(r.up);
    try std.testing.expect(r.timings.tls_ns > r.timings.connect_ns);

    const plain = check(.{ .scheme = .http, .host = "example.com", .port = 80, .path = "/" }, 10 * std.time.ns_per_s, .{});
    try std.testing.expect(plain.up);
}
