//! Minimal DNS client: one A-record query over UDP, fiber-aware.
//! Avoids getaddrinfo(3), which would block the only thread.

const std = @import("std");
const net = @import("net.zig");
const sys = @import("sys.zig");
const io = @import("io.zig");
const build_options = @import("build_options");

pub const ResolveError = error{ NoNameserver, Timeout, NxDomain, ServerFailure, NoAnswer, Malformed, SocketFailed };
pub const EncodeError = error{ InvalidName, NoSpaceLeft };

const type_a = 1;
const class_in = 1;
const header_len = 12;

/// Header flag bits we care about.
const flag_qr: u16 = 0x8000; // this is a response
const flag_rd: u16 = 0x0100; // recursion desired
const rcode_mask: u16 = 0x000f;
const rcode_nxdomain = 3;

const fallback_nameserver: net.Ip4 = .{ 127, 0, 0, 53 };

/// Read the first IPv4 `nameserver` line from /etc/resolv.conf, falling back to 127.0.0.53
/// (systemd-resolved's stub). Blocking, so call it once at startup.
pub fn systemNameserver() net.Ip4 {
    var buf: [4096]u8 = undefined;
    const text = sys.readFileBuf("/etc/resolv.conf", &buf) catch return fallback_nameserver;
    return parseResolvConf(text) orelse fallback_nameserver;
}

/// First "nameserver <IPv4>" in resolv.conf text. IPv6 nameservers are
/// skipped (we only speak to IPv4). Comments start with '#' or ';'.
pub fn parseResolvConf(text: []const u8) ?net.Ip4 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const end = std.mem.indexOfAny(u8, raw, "#;") orelse raw.len;
        var words = std.mem.tokenizeAny(u8, raw[0..end], " \t\r");
        const key = words.next() orelse continue;
        if (!std.mem.eql(u8, key, "nameserver")) continue;
        const addr = words.next() orelse continue;
        if (net.parseIp4(addr)) |ip| return ip;
    }
    return null;
}

/// Build a query packet into `buf`: 12-byte header (id, RD flag, qdcount=1),
/// QNAME as length-prefixed labels, QTYPE=A(1), QCLASS=IN(1). Returns the used slice.
pub fn encodeQuery(buf: []u8, id: u16, host: []const u8) EncodeError![]u8 {
    // A trailing dot ("github.com.") means the same name.
    const name = if (std.mem.endsWith(u8, host, ".")) host[0 .. host.len - 1] else host;
    // Encoded name = name.len + 2 bytes (first length byte and the root 0) and is capped at 255.
    if (name.len == 0 or name.len + 2 > 255) return error.InvalidName;
    if (buf.len < header_len + name.len + 2 + 4) return error.NoSpaceLeft;

    std.mem.writeInt(u16, buf[0..2], id, .big);
    std.mem.writeInt(u16, buf[2..4], flag_rd, .big);
    std.mem.writeInt(u16, buf[4..6], 1, .big); // QDCOUNT
    @memset(buf[6..12], 0); // ANCOUNT, NSCOUNT, ARCOUNT

    var pos: usize = header_len;
    var labels = std.mem.splitScalar(u8, name, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63) return error.InvalidName;
        buf[pos] = @intCast(label.len);
        @memcpy(buf[pos + 1 ..][0..label.len], label);
        pos += 1 + label.len;
    }
    buf[pos] = 0; // root label
    pos += 1;
    std.mem.writeInt(u16, buf[pos..][0..2], type_a, .big);
    std.mem.writeInt(u16, buf[pos + 2 ..][0..2], class_in, .big);
    return buf[0 .. pos + 4];
}

/// Return the offset just past the (possibly compressed) name at `pos`.
/// We never need the name's text: we asked one question, so any A record
/// in the answer section is for it (or for a CNAME target of it).
fn skipName(packet: []const u8, start: usize) ResolveError!usize {
    var pos = start;
    while (true) {
        if (pos >= packet.len) return error.Malformed;
        const len = packet[pos];
        switch (len & 0xC0) {
            0x00 => {
                if (len == 0) return pos + 1; // root label: end of name
                pos += 1 + len;
            },
            // Compression pointer: 2 bytes, and the name ends here for our purposes.
            0xC0 => {
                if (pos + 2 > packet.len) return error.Malformed;
                return pos + 2;
            },
            else => return error.Malformed, // 0x40 / 0x80 are reserved
        }
    }
}

fn readU16(packet: []const u8, pos: usize) ResolveError!u16 {
    if (pos + 2 > packet.len) return error.Malformed;
    return std.mem.readInt(u16, packet[pos..][0..2], .big);
}

/// Parse a response for `id`: check RCODE, skip the question, walk answers
/// (handle 0xC0 name compression) and return the first TYPE=A rdata.
/// CNAME records ahead of the A record are skipped.
pub fn decodeAnswer(packet: []const u8, id: u16) ResolveError!net.Ip4 {
    if (packet.len < header_len) return error.Malformed;
    if (try readU16(packet, 0) != id) return error.Malformed;
    const flags = try readU16(packet, 2);
    if (flags & flag_qr == 0) return error.Malformed;
    switch (flags & rcode_mask) {
        0 => {},
        rcode_nxdomain => return error.NxDomain,
        else => return error.ServerFailure,
    }
    const qdcount = try readU16(packet, 4);
    const ancount = try readU16(packet, 6);

    var pos: usize = header_len;
    for (0..qdcount) |_| pos = try skipName(packet, pos) + 4; // + QTYPE, QCLASS

    for (0..ancount) |_| {
        pos = try skipName(packet, pos);
        // TYPE(2) CLASS(2) TTL(4) RDLENGTH(2) then RDATA.
        const rtype = try readU16(packet, pos);
        const rclass = try readU16(packet, pos + 2);
        const rdlength = try readU16(packet, pos + 8);
        const rdata = pos + 10;
        if (rdata + rdlength > packet.len) return error.Malformed;
        if (rtype == type_a and rclass == class_in) {
            if (rdlength != 4) return error.Malformed;
            return packet[rdata..][0..4].*;
        }
        pos = rdata + rdlength;
    }
    return error.NoAnswer;
}

/// How long one attempt waits before the query is sent again.
const attempt_timeout_ns = 2 * std.time.ns_per_s;

/// sendto the nameserver, waitFd(.readable) with deadline, recvfrom, decode.
/// One retry if the first attempt times out (UDP can drop packets).
/// Literal IPv4 addresses ("93.184.216.34") are returned without a query.
///
/// /etc/resolv.conf is read again on every lookup: connecting or dropping a
/// VPN rewrites it (the home resolver while the tunnel is up, the local
/// network's otherwise), and a long-running monitor must follow. It is a
/// tiny local file, so the (blocking) read costs microseconds.
pub fn resolve(host: []const u8, deadline_ns: u64) ResolveError!net.Ip4 {
    if (net.parseIp4(host)) |ip| return ip;
    return resolveVia(systemNameserver(), 53, host, deadline_ns);
}

/// `resolve` against a given server (tests point this at a local fake).
pub fn resolveVia(server: net.Ip4, port: u16, host: []const u8, deadline_ns: u64) ResolveError!net.Ip4 {
    var query_buf: [512]u8 = undefined;
    var id: u16 = undefined;
    _ = std.os.linux.getrandom(std.mem.asBytes(&id), @sizeOf(u16), 0);
    const query = encodeQuery(&query_buf, id, host) catch return error.Malformed;

    const fd = net.openSocket(std.os.linux.SOCK.DGRAM) catch return error.SocketFailed;
    defer _ = std.os.linux.close(fd);
    // connect() on UDP just fixes the peer: plain send/recv, and the kernel
    // drops datagrams from anyone else.
    const sa = net.sockaddrIn(server, port);
    if (std.os.linux.errno(std.os.linux.connect(fd, &sa, @sizeOf(@TypeOf(sa)))) != .SUCCESS) return error.SocketFailed;

    for (0..2) |attempt| {
        if (std.os.linux.errno(std.os.linux.sendto(fd, query.ptr, query.len, 0, null, 0)) != .SUCCESS)
            return error.SocketFailed;
        const attempt_deadline = @min(deadline_ns, io.deadlineIn(attempt_timeout_ns));
        if (awaitAnswer(fd, id, attempt_deadline)) |ip| {
            return ip;
        } else |err| switch (err) {
            error.Timeout => if (attempt == 1 or io.nowNs() >= deadline_ns) return error.Timeout,
            else => return err,
        }
    }
    unreachable;
}

/// Receive datagrams until one decodes as the answer to `id`.
fn awaitAnswer(fd: std.os.linux.fd_t, id: u16, deadline_ns: u64) ResolveError!net.Ip4 {
    var buf: [1500]u8 = undefined;
    while (true) {
        io.waitFd(fd, .readable, deadline_ns) catch |err| return switch (err) {
            error.Timeout => error.Timeout,
            error.WaitFailed => error.SocketFailed,
        };
        const rc = std.os.linux.recvfrom(fd, &buf, buf.len, 0, null, null);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => {},
            .AGAIN, .INTR => continue,
            // ICMP port unreachable: nothing listens on port 53 there.
            .CONNREFUSED => return error.NoNameserver,
            else => return error.SocketFailed,
        }
        // A stale reply to an earlier attempt has another id: keep waiting.
        return decodeAnswer(buf[0..rc], id) catch |err| switch (err) {
            error.Malformed => continue,
            else => err,
        };
    }
}

const testing = std.testing;
const implemented = true;

test "encodeQuery writes length-prefixed labels" {
    if (!implemented) return error.SkipZigTest;
    var buf: [512]u8 = undefined;
    const q = try encodeQuery(&buf, 0x1234, "github.com");
    try testing.expectEqualSlices(u8, "\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00", q[0..12]);
    try testing.expectEqualSlices(u8, "\x06github\x03com\x00", q[12 .. 12 + 12]);
    try testing.expectEqualSlices(u8, "\x00\x01\x00\x01", q[24..]);
    try testing.expectEqual(@as(usize, 28), q.len);
}

test "encodeQuery rejects bad names and small buffers" {
    var buf: [512]u8 = undefined;
    try testing.expectEqualSlices(u8, "\x06github\x03com\x00", (try encodeQuery(&buf, 1, "github.com."))[12..24]);
    try testing.expectError(error.InvalidName, encodeQuery(&buf, 1, ""));
    try testing.expectError(error.InvalidName, encodeQuery(&buf, 1, "a..b"));
    var long: [68]u8 = undefined; // a 64-byte label is one too many
    @memset(long[0..64], 'x');
    @memcpy(long[64..], ".com");
    try testing.expectError(error.InvalidName, encodeQuery(&buf, 1, &long));
    var small: [20]u8 = undefined;
    try testing.expectError(error.NoSpaceLeft, encodeQuery(&small, 1, "github.com"));
}

/// A response to "www.example.com A": a CNAME to example.com (using a
/// compression pointer back to the question), then the A record.
const cname_then_a =
    // header: id 0xabcd, flags QR|RD|RA, qd=1 an=2 ns=0 ar=0
    "\xab\xcd\x81\x80\x00\x01\x00\x02\x00\x00\x00\x00" ++
    // question at offset 12: www.example.com A IN
    "\x03www\x07example\x03com\x00" ++ "\x00\x01\x00\x01" ++
    // answer 1: name = ptr to 12, CNAME IN, ttl 300, rdlength 2, rdata = ptr to "example.com" at 16
    "\xc0\x0c" ++ "\x00\x05\x00\x01" ++ "\x00\x00\x01\x2c" ++ "\x00\x02" ++ "\xc0\x10" ++
    // answer 2: name = ptr to 16, A IN, ttl 300, rdlength 4, 93.184.216.34
    "\xc0\x10" ++ "\x00\x01\x00\x01" ++ "\x00\x00\x01\x2c" ++ "\x00\x04" ++ "\x5d\xb8\xd8\x22";

test "decodeAnswer skips a CNAME and follows compression" {
    try testing.expectEqual(net.Ip4{ 93, 184, 216, 34 }, try decodeAnswer(cname_then_a, 0xabcd));
}

test "decodeAnswer error cases" {
    try testing.expectError(error.Malformed, decodeAnswer(cname_then_a, 0x1111)); // wrong id
    try testing.expectError(error.Malformed, decodeAnswer(cname_then_a[0..40], 0xabcd)); // truncated
    try testing.expectError(error.Malformed, decodeAnswer("\xab\xcd", 0xabcd));

    // NXDOMAIN: RCODE 3, no answers.
    var nx = cname_then_a[0..33].*;
    nx[3] = 0x83;
    nx[7] = 0;
    try testing.expectError(error.NxDomain, decodeAnswer(&nx, 0xabcd));

    // SERVFAIL: RCODE 2.
    nx[3] = 0x82;
    try testing.expectError(error.ServerFailure, decodeAnswer(&nx, 0xabcd));

    // Only the CNAME, no A record.
    var only_cname = cname_then_a[0..47].*;
    only_cname[7] = 1;
    try testing.expectError(error.NoAnswer, decodeAnswer(&only_cname, 0xabcd));

    // A query echoed back (QR bit clear) is not a response.
    var query = cname_then_a.*;
    query[2] = 0x01;
    try testing.expectError(error.Malformed, decodeAnswer(&query, 0xabcd));
}

test "parseResolvConf" {
    try testing.expectEqual(@as(?net.Ip4, .{ 10, 0, 0, 1 }), parseResolvConf(
        \\# Generated by NetworkManager
        \\search lan
        \\nameserver fe80::1%eth0
        \\  nameserver   10.0.0.1   # router
        \\nameserver 1.1.1.1
        \\
    ));
    try testing.expectEqual(@as(?net.Ip4, null), parseResolvConf("search lan\n; nameserver 1.1.1.1\nnameserver\n"));
}

test "resolve returns IPv4 literals without a query" {
    try testing.expectEqual(net.Ip4{ 127, 0, 0, 1 }, try resolve("127.0.0.1", 0));
}

/// Fork a one-shot fake DNS server on a loopback UDP socket. It answers the
/// first query with `cname_then_a`, patched to the query's id, after
/// ignoring `drop` queries (to exercise the retry).
fn fakeDnsServer(drop: usize) !struct { pid: std.os.linux.pid_t, port: u16 } {
    const linux = std.os.linux;
    const fd = try net.openSocket(linux.SOCK.DGRAM);
    var sa = net.sockaddrIn(.{ 127, 0, 0, 1 }, 0);
    if (linux.errno(linux.bind(fd, @ptrCast(&sa), @sizeOf(@TypeOf(sa)))) != .SUCCESS) return error.SocketFailed;
    var len: linux.socklen_t = @sizeOf(@TypeOf(sa));
    _ = linux.getsockname(fd, @ptrCast(&sa), &len);

    const pid: linux.pid_t = @intCast(linux.fork());
    if (pid == 0) {
        var buf: [512]u8 = undefined;
        var seen: usize = 0;
        while (true) {
            var pfd = [1]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN }};
            if (linux.poll(&pfd, 1, 5000) == 0) linux.exit_group(1);
            var from: linux.sockaddr.in = undefined;
            var from_len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
            const rc = linux.recvfrom(fd, &buf, buf.len, 0, @ptrCast(&from), &from_len);
            if (linux.errno(rc) != .SUCCESS) continue;
            seen += 1;
            if (seen <= drop) continue;
            var reply = cname_then_a.*;
            reply[0] = buf[0];
            reply[1] = buf[1];
            _ = linux.sendto(fd, &reply, reply.len, 0, @ptrCast(&from), from_len);
            linux.exit_group(0);
        }
    }
    _ = linux.close(fd);
    return .{ .pid = pid, .port = std.mem.bigToNative(u16, sa.port) };
}

fn reap(pid: std.os.linux.pid_t) void {
    var status: i32 = 0;
    _ = std.os.linux.wait4(pid, &status, 0, null);
}

test "resolveVia gets an A record from a local fake server" {
    const srv = try fakeDnsServer(0);
    defer reap(srv.pid);
    const ip = try resolveVia(.{ 127, 0, 0, 1 }, srv.port, "www.example.com", io.deadlineIn(3 * std.time.ns_per_s));
    try testing.expectEqual(net.Ip4{ 93, 184, 216, 34 }, ip);
}

test "resolveVia retries after a dropped query" {
    const srv = try fakeDnsServer(1);
    defer reap(srv.pid);
    const ip = try resolveVia(.{ 127, 0, 0, 1 }, srv.port, "www.example.com", io.deadlineIn(5 * std.time.ns_per_s));
    try testing.expectEqual(net.Ip4{ 93, 184, 216, 34 }, ip);
}

test "resolveVia: nothing listening" {
    const l = try net.listenLoopback(); // a TCP port is a free UDP port too, almost always
    _ = std.os.linux.close(l.fd);
    const r = resolveVia(.{ 127, 0, 0, 1 }, l.port, "example.com", io.deadlineIn(300 * std.time.ns_per_ms));
    try testing.expect(r == error.NoNameserver or r == error.Timeout);
}

test "resolve against the system nameserver (-Dnet-tests=true)" {
    if (!build_options.net_tests) return error.SkipZigTest;
    const ip = try resolve("example.com", io.deadlineIn(5 * std.time.ns_per_s));
    try testing.expect(ip[0] != 0);
    try testing.expectError(error.NxDomain, resolve("does-not-exist.invalid", io.deadlineIn(5 * std.time.ns_per_s)));
}
