//! Non-blocking TCP sockets. When a syscall says EAGAIN we wait in io.waitFd,
//! which parks the fiber (or polls, without fibers) instead of blocking.
//! Exposes std.Io.Reader / std.Io.Writer so std.crypto.tls can sit on top.

const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const io = @import("io.zig");

pub const Ip4 = [4]u8;

/// Dotted-quad IPv4 literal ("93.184.216.34") or null. Pure, so DNS can
/// skip the query for literals and resolv.conf parsing can reuse it.
pub fn parseIp4(text: []const u8) ?Ip4 {
    var out: Ip4 = undefined;
    var it = std.mem.splitScalar(u8, text, '.');
    for (&out) |*octet| {
        const part = it.next() orelse return null;
        // No empty parts, signs or leading zeros ("01" is octal to inet_aton).
        if (part.len == 0 or part.len > 3 or (part.len > 1 and part[0] == '0')) return null;
        for (part) |ch| if (!std.ascii.isDigit(ch)) return null;
        octet.* = std.fmt.parseInt(u8, part, 10) catch return null;
    }
    if (it.next() != null) return null;
    return out;
}

/// sockaddr_in for `addr:port` (both stored in network byte order).
pub fn sockaddrIn(addr: Ip4, port: u16) linux.sockaddr.in {
    return .{ .port = std.mem.nativeToBig(u16, port), .addr = @bitCast(addr) };
}

pub const ConnectError = error{ ConnectionRefused, Timeout, NetworkUnreachable, SocketFailed, Unexpected };
pub const IoError = error{ Timeout, ConnectionReset, Unexpected };

/// Create a non-blocking, close-on-exec socket.
pub fn openSocket(sock_type: u32) error{SocketFailed}!linux.fd_t {
    const rc = linux.socket(linux.AF.INET, sock_type | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(rc) != .SUCCESS) return error.SocketFailed;
    return @intCast(rc);
}

fn connectErr(e: linux.E) ConnectError {
    return switch (e) {
        .CONNREFUSED => error.ConnectionRefused,
        .NETUNREACH, .HOSTUNREACH, .ADDRNOTAVAIL => error.NetworkUnreachable,
        .TIMEDOUT => error.Timeout,
        else => error.Unexpected,
    };
}

pub const Socket = struct {
    fd: linux.fd_t,
    /// Absolute monotonic deadline for every operation on this socket.
    deadline_ns: u64,

    /// socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC),
    /// connect -> EINPROGRESS -> waitFd(.writable) -> getsockopt(SO_ERROR).
    pub fn connect(addr: Ip4, port: u16, deadline_ns: u64) ConnectError!Socket {
        const fd = try openSocket(linux.SOCK.STREAM);
        errdefer _ = linux.close(fd);

        const sa = sockaddrIn(addr, port);
        switch (linux.errno(linux.connect(fd, &sa, @sizeOf(@TypeOf(sa))))) {
            .SUCCESS => {},
            // The normal case for a non-blocking socket: the handshake is under way.
            .INPROGRESS, .INTR => {
                io.waitFd(fd, .writable, deadline_ns) catch |err| switch (err) {
                    error.Timeout => return error.Timeout,
                    error.WaitFailed => return error.Unexpected,
                };
                // Writable means "finished", not "succeeded": ask how it went.
                var so_error: i32 = 0;
                var len: linux.socklen_t = @sizeOf(i32);
                if (linux.errno(linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.ERROR, std.mem.asBytes(&so_error), &len)) != .SUCCESS)
                    return error.Unexpected;
                if (so_error != 0) return connectErr(@fromBackingInt(@intCast(so_error)));
            },
            else => |e| return connectErr(e),
        }
        return .{ .fd = fd, .deadline_ns = deadline_ns };
    }

    pub fn close(self: *Socket) void {
        if (self.fd >= 0) _ = linux.close(self.fd);
        self.fd = -1;
    }

    /// read(2), waiting on EAGAIN. Returns 0 at EOF.
    pub fn read(self: *Socket, buf: []u8) IoError!usize {
        while (true) {
            const rc = linux.read(self.fd, buf.ptr, buf.len);
            switch (linux.errno(rc)) {
                .SUCCESS => return rc,
                .INTR => {},
                .AGAIN => try self.wait(.readable),
                .CONNRESET => return error.ConnectionReset,
                else => return error.Unexpected,
            }
        }
    }

    /// Write the whole slice, waiting on EAGAIN. MSG_NOSIGNAL so a closed
    /// peer gives EPIPE instead of killing the process with SIGPIPE.
    pub fn writeAll(self: *Socket, bytes: []const u8) IoError!void {
        var rest = bytes;
        while (rest.len > 0) {
            const rc = linux.sendto(self.fd, rest.ptr, rest.len, linux.MSG.NOSIGNAL, null, 0);
            switch (linux.errno(rc)) {
                .SUCCESS => rest = rest[rc..],
                .INTR => {},
                .AGAIN => try self.wait(.writable),
                .PIPE, .CONNRESET => return error.ConnectionReset,
                else => return error.Unexpected,
            }
        }
    }

    fn wait(self: *Socket, interest: io.Interest) IoError!void {
        io.waitFd(self.fd, interest, self.deadline_ns) catch |err| return switch (err) {
            error.Timeout => error.Timeout,
            error.WaitFailed => error.Unexpected,
        };
    }
};

/// std.Io.Reader over a Socket. `interface` must stay at a stable address
/// (we recover `Self` from it with @fieldParentPtr), so don't copy this
/// after init. The real error is kept in `err`, since the Reader interface
/// only has error.ReadFailed.
pub const SocketReader = struct {
    sock: *Socket,
    interface: Io.Reader,
    err: ?IoError = null,

    pub fn init(sock: *Socket, buffer: []u8) SocketReader {
        return .{ .sock = sock, .interface = .{
            .vtable = &.{ .stream = stream },
            .buffer = buffer,
            .seek = 0,
            .end = 0,
        } };
    }

    fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const self: *SocketReader = @alignCast(@fieldParentPtr("interface", r));
        const dest = limit.slice(try w.writableSliceGreedy(1));
        const n = self.sock.read(dest) catch |err| {
            self.err = err;
            return error.ReadFailed;
        };
        if (n == 0) return error.EndOfStream;
        w.advance(n);
        return n;
    }
};

/// std.Io.Writer over a Socket. Same address rule as SocketReader.
pub const SocketWriter = struct {
    sock: *Socket,
    interface: Io.Writer,
    err: ?IoError = null,

    pub fn init(sock: *Socket, buffer: []u8) SocketWriter {
        return .{ .sock = sock, .interface = .{
            .vtable = &.{ .drain = drain },
            .buffer = buffer,
        } };
    }

    /// Send what's buffered, then `data`, with the last slice repeated
    /// `splat` times. Returns how many bytes of `data` were consumed (the
    /// buffered bytes don't count).
    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *SocketWriter = @alignCast(@fieldParentPtr("interface", w));
        self.send(w.buffer[0..w.end]) catch return error.WriteFailed;
        w.end = 0;

        var consumed: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            self.send(bytes) catch return error.WriteFailed;
            consumed += bytes.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            self.send(last) catch return error.WriteFailed;
            consumed += last.len;
        }
        return consumed;
    }

    fn send(self: *SocketWriter, bytes: []const u8) IoError!void {
        self.sock.writeAll(bytes) catch |err| {
            self.err = err;
            return err;
        };
    }
};

// ---- tests (all local: socketpairs and loopback) --------------------------

const testing = std.testing;

/// Two connected non-blocking stream sockets wrapped as `Socket`s.
fn socketPair(deadline_ns: u64) ![2]Socket {
    var fds: [2]linux.fd_t = undefined;
    const rc = linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0, &fds);
    if (linux.errno(rc) != .SUCCESS) return error.SocketFailed;
    return .{ .{ .fd = fds[0], .deadline_ns = deadline_ns }, .{ .fd = fds[1], .deadline_ns = deadline_ns } };
}

/// A listening loopback TCP socket on a kernel-chosen port.
pub fn listenLoopback() !struct { fd: linux.fd_t, port: u16 } {
    const fd = try openSocket(linux.SOCK.STREAM);
    errdefer _ = linux.close(fd);
    var sa = sockaddrIn(.{ 127, 0, 0, 1 }, 0);
    if (linux.errno(linux.bind(fd, @ptrCast(&sa), @sizeOf(@TypeOf(sa)))) != .SUCCESS) return error.SocketFailed;
    if (linux.errno(linux.listen(fd, 8)) != .SUCCESS) return error.SocketFailed;
    var len: linux.socklen_t = @sizeOf(@TypeOf(sa));
    if (linux.errno(linux.getsockname(fd, @ptrCast(&sa), &len)) != .SUCCESS) return error.SocketFailed;
    return .{ .fd = fd, .port = std.mem.bigToNative(u16, sa.port) };
}

test "parseIp4" {
    try testing.expectEqual(@as(?Ip4, .{ 93, 184, 216, 34 }), parseIp4("93.184.216.34"));
    try testing.expectEqual(@as(?Ip4, .{ 0, 0, 0, 0 }), parseIp4("0.0.0.0"));
    try testing.expectEqual(@as(?Ip4, null), parseIp4("256.1.1.1"));
    try testing.expectEqual(@as(?Ip4, null), parseIp4("1.2.3"));
    try testing.expectEqual(@as(?Ip4, null), parseIp4("1.2.3.4.5"));
    try testing.expectEqual(@as(?Ip4, null), parseIp4("1..3.4"));
    try testing.expectEqual(@as(?Ip4, null), parseIp4("01.2.3.4"));
    try testing.expectEqual(@as(?Ip4, null), parseIp4("+1.2.3.4"));
    try testing.expectEqual(@as(?Ip4, null), parseIp4("github.com"));
}

test "connect to a loopback listener, refused once it's closed" {
    const l = try listenLoopback();
    var s = try Socket.connect(.{ 127, 0, 0, 1 }, l.port, io.deadlineIn(std.time.ns_per_s));
    s.close();
    _ = linux.close(l.fd);
    try testing.expectError(error.ConnectionRefused, Socket.connect(.{ 127, 0, 0, 1 }, l.port, io.deadlineIn(std.time.ns_per_s)));
}

test "SocketReader/SocketWriter round trip, EOF and timeout" {
    var pair = try socketPair(io.deadlineIn(std.time.ns_per_s));
    defer for (&pair) |*s| s.close();

    var wbuf: [8]u8 = undefined; // smaller than the message, so drain runs mid-write
    var sw: SocketWriter = .init(&pair[0], &wbuf);
    try sw.interface.writeAll("GET / HTTP/1.1\r\n");
    try sw.interface.splatByteAll('x', 3);
    try sw.interface.writeAll("\n");
    try sw.interface.flush();

    var rbuf: [64]u8 = undefined;
    var sr: SocketReader = .init(&pair[1], &rbuf);
    try testing.expectEqualStrings("GET / HTTP/1.1\r", try sr.interface.takeDelimiterExclusive('\n'));
    sr.interface.toss(1);
    try testing.expectEqualStrings("xxx", try sr.interface.takeDelimiterExclusive('\n'));

    // Nothing more to read before the deadline -> Timeout, kept in `err`.
    pair[1].deadline_ns = io.deadlineIn(10 * std.time.ns_per_ms);
    sr.interface.toss(1);
    try testing.expectError(error.ReadFailed, sr.interface.takeByte());
    try testing.expectEqual(@as(?IoError, error.Timeout), sr.err);

    // Peer closed -> EndOfStream.
    pair[0].close();
    pair[1].deadline_ns = io.deadlineIn(std.time.ns_per_s);
    var sr2: SocketReader = .init(&pair[1], &rbuf);
    try testing.expectError(error.EndOfStream, sr2.interface.takeByte());
}

test "writeAll to a closed peer reports ConnectionReset, not SIGPIPE" {
    var pair = try socketPair(io.deadlineIn(std.time.ns_per_s));
    defer pair[0].close();
    pair[1].close();
    try testing.expectError(error.ConnectionReset, pair[0].writeAll("hello"));
}
