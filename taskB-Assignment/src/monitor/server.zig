//! Tiny HTTP/1.1 server for the status page. One accept-loop fiber, plus
//! one short-lived fiber per connection.

const std = @import("std");
const linux = std.os.linux;
const fiber = @import("fiber");
const state = @import("state.zig");
const page = @import("page.zig");
const io = @import("io.zig");
const net = @import("net.zig");

/// A connection fiber only renders a page; it doesn't need the TLS-sized stack.
const conn_stack_size = 64 * 1024;
/// Slow or idle clients are dropped after this long.
const request_timeout_ns = 5 * std.time.ns_per_s;

pub const Server = struct {
    gpa: std.mem.Allocator,
    app: *const state.App,
    listen_fd: linux.fd_t = -1,

    /// socket(NONBLOCK) + SO_REUSEADDR + bind(0.0.0.0:port) + listen.
    pub fn listen(self: *Server, port: u16) !void {
        const fd = try net.openSocket(linux.SOCK.STREAM);
        errdefer _ = linux.close(fd);
        // Restarting the monitor shouldn't fail for a minute with EADDRINUSE.
        const one: i32 = 1;
        _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, std.mem.asBytes(&one), @sizeOf(i32));
        const sa = net.sockaddrIn(.{ 0, 0, 0, 0 }, port);
        switch (linux.errno(linux.bind(fd, @ptrCast(&sa), @sizeOf(@TypeOf(sa))))) {
            .SUCCESS => {},
            .ADDRINUSE => return error.AddressInUse,
            .ACCES => return error.AccessDenied,
            else => return error.BindFailed,
        }
        if (linux.errno(linux.listen(fd, 64)) != .SUCCESS) return error.ListenFailed;
        self.listen_fd = fd;
    }

    /// Fiber body (pass `self` via io.spawnTyped). Loops: waitFd(listen_fd, .readable),
    /// accept4(SOCK_NONBLOCK), spawn a connection fiber.
    pub fn acceptLoop(self: *Server) void {
        while (true) {
            io.waitFd(self.listen_fd, .readable, io.no_deadline) catch continue;
            while (true) { // accept everything that's queued
                const rc = linux.accept4(self.listen_fd, null, null, linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC);
                switch (linux.errno(rc)) {
                    .SUCCESS => self.spawnConnection(@intCast(rc)),
                    .INTR, .CONNABORTED => continue,
                    else => break, // EAGAIN: queue drained; anything else: try again later
                }
            }
        }
    }

    const Conn = struct { server: *Server, fd: linux.fd_t };

    fn spawnConnection(self: *Server, fd: linux.fd_t) void {
        const c = self.gpa.create(Conn) catch {
            _ = linux.close(fd);
            return;
        };
        c.* = .{ .server = self, .fd = fd };
        io.spawnTyped(Conn, connMain, c, conn_stack_size) catch {
            self.gpa.destroy(c);
            _ = linux.close(fd);
        };
    }

    fn connMain(c: *Conn) void {
        const self = c.server;
        const fd = c.fd;
        self.gpa.destroy(c);
        self.handle(fd);
    }

    /// Read the request line, route "/" -> renderHtml, "/api/status" -> renderJson,
    /// anything else 404. Always "Connection: close". Closes `fd`.
    pub fn handle(self: *Server, fd: linux.fd_t) void {
        var sock: net.Socket = .{ .fd = fd, .deadline_ns = io.deadlineIn(request_timeout_ns) };
        defer sock.close();

        var rbuf: [4096]u8 = undefined;
        var sr: net.SocketReader = .init(&sock, &rbuf);
        var route_buf: [256]u8 = undefined;
        const route = readRequest(&sr.interface, &route_buf) catch return;
        const r = route orelse {
            respond(&sock, "405 Method Not Allowed", "text/plain", "only GET\n");
            return;
        };

        var body: std.Io.Writer.Allocating = .init(self.gpa);
        defer body.deinit();
        if (std.mem.eql(u8, r, "/")) {
            page.renderHtml(&body.writer, self.app) catch return;
            respond(&sock, "200 OK", "text/html; charset=utf-8", body.written());
        } else if (std.mem.eql(u8, r, "/api/status")) {
            page.renderJson(&body.writer, self.app) catch return;
            respond(&sock, "200 OK", "application/json", body.written());
        } else {
            respond(&sock, "404 Not Found", "text/plain", "not found\n");
        }
    }
};

/// Read the request line and the headers after it. Returns the path for a
/// GET ("/api/status", query string dropped, copied into `route_buf`), or
/// null for any other method.
///
/// The headers are read and thrown away before answering: closing a socket
/// with unread data in it makes the kernel send a reset (RST) instead of a
/// normal close, and the browser can lose the response.
fn readRequest(r: *std.Io.Reader, route_buf: *[256]u8) error{BadRequest}!?[]const u8 {
    const line = r.takeDelimiterExclusive('\n') catch return error.BadRequest;
    // Copy the path out now: reading the headers refills the buffer `line` is in.
    const route: ?[]const u8 = if (requestPath(std.mem.trimEnd(u8, line, "\r"))) |path| blk: {
        const p = path[0 .. std.mem.indexOfScalar(u8, path, '?') orelse path.len];
        const n = @min(p.len, route_buf.len);
        @memcpy(route_buf[0..n], p[0..n]);
        break :blk route_buf[0..n];
    } else null;
    r.toss(1); // the request line's '\n'

    // Headers, up to the blank line that ends them (or until the client stops
    // sending, or a line is too long for the buffer).
    while (true) {
        const h = r.takeDelimiterExclusive('\n') catch break;
        r.toss(1);
        if (std.mem.trimEnd(u8, h, "\r").len == 0) break;
    }
    return route;
}

fn respond(sock: *net.Socket, status: []const u8, content_type: []const u8, body: []const u8) void {
    var head: [256]u8 = undefined;
    const h = std.fmt.bufPrint(&head, "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n", .{ status, content_type, body.len }) catch return;
    sock.writeAll(h) catch return;
    sock.writeAll(body) catch return;
}

/// "GET /api/status HTTP/1.1" -> "/api/status"
pub fn requestPath(line: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeScalar(u8, line, ' ');
    const method = it.next() orelse return null;
    if (!std.mem.eql(u8, method, "GET")) return null;
    return it.next();
}

test "readRequest returns the path and consumes the headers" {
    var buf: [256]u8 = undefined;
    var r: std.Io.Reader = .fixed("GET /api/status?x=1 HTTP/1.1\r\nHost: x\r\nAccept: */*\r\n\r\nAFTER");
    try std.testing.expectEqualStrings("/api/status", (try readRequest(&r, &buf)).?);
    try std.testing.expectEqualStrings("AFTER", r.buffered());

    var post: std.Io.Reader = .fixed("POST / HTTP/1.1\r\nContent-Length: 0\r\n\r\n");
    try std.testing.expectEqual(@as(?[]const u8, null), try readRequest(&post, &buf));
    try std.testing.expectEqual(@as(usize, 0), post.buffered().len);
}

test "requestPath" {
    try std.testing.expectEqualStrings("/api/status", requestPath("GET /api/status HTTP/1.1").?);
    try std.testing.expectEqual(@as(?[]const u8, null), requestPath("POST / HTTP/1.1"));
}

/// Send `request` to a Server.handle over a socketpair and return the reply.
fn roundTrip(srv: *Server, request: []const u8, out: []u8) ![]const u8 {
    var fds: [2]linux.fd_t = undefined;
    if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0, &fds)) != .SUCCESS)
        return error.SocketFailed;
    var client: net.Socket = .{ .fd = fds[0], .deadline_ns = io.deadlineIn(std.time.ns_per_s) };
    defer client.close();
    try client.writeAll(request);
    srv.handle(fds[1]); // blocking mode: reads the request, writes, closes
    var n: usize = 0;
    while (true) {
        const got = try client.read(out[n..]);
        if (got == 0) break;
        n += got;
    }
    return out[0..n];
}

test "handle routes /, /api/status and 404" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const config = @import("config.zig");
    const targets = try config.parseFile(arena.allocator(), "github.com\n", null);
    const app = try state.App.init(arena.allocator(), .{}, targets);
    var srv: Server = .{ .gpa = std.testing.allocator, .app = &app };

    var buf: [16 * 1024]u8 = undefined;
    const html = try roundTrip(&srv, "GET / HTTP/1.1\r\nHost: x\r\nUser-Agent: test\r\nAccept: */*\r\n\r\n", &buf);
    try std.testing.expect(std.mem.startsWith(u8, html, "HTTP/1.1 200 OK\r\nContent-Type: text/html"));
    try std.testing.expect(std.mem.indexOf(u8, html, "https://github.com/") != null);

    const json = try roundTrip(&srv, "GET /api/status?x=1 HTTP/1.1\r\n\r\n", &buf);
    try std.testing.expect(std.mem.indexOf(u8, json, "application/json") != null);
    try std.testing.expect(std.mem.endsWith(u8, json, "]}\n"));

    try std.testing.expect(std.mem.startsWith(u8, try roundTrip(&srv, "GET /nope HTTP/1.1\r\n\r\n", &buf), "HTTP/1.1 404"));
    try std.testing.expect(std.mem.startsWith(u8, try roundTrip(&srv, "DELETE / HTTP/1.1\r\n\r\n", &buf), "HTTP/1.1 405"));
}

test "listen on an ephemeral port" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const app = try state.App.init(arena.allocator(), .{}, &.{});
    var srv: Server = .{ .gpa = std.testing.allocator, .app = &app };
    try srv.listen(0);
    _ = linux.close(srv.listen_fd);
}
