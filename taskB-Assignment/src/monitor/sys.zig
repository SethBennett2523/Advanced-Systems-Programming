//! Small blocking file helpers over raw Linux syscalls (std.fs moved to
//! std.Io, and these only run at startup, before any fiber exists).

const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;

pub const ReadError = error{ FileNotFound, AccessDenied, ReadFailed } || Allocator.Error;

fn openRead(path: [*:0]const u8) ReadError!linux.fd_t {
    while (true) {
        const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            .NOENT, .NOTDIR => return error.FileNotFound,
            .ACCES, .PERM => return error.AccessDenied,
            else => return error.ReadFailed,
        }
    }
}

/// read(2) once, retrying on EINTR. 0 means EOF.
fn readSome(fd: linux.fd_t, buf: []u8) ReadError!usize {
    while (true) {
        const rc = linux.read(fd, buf.ptr, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => return rc,
            .INTR => continue,
            else => return error.ReadFailed,
        }
    }
}

/// Read up to `buf.len` bytes of the file; anything after that is ignored.
pub fn readFileBuf(path: [*:0]const u8, buf: []u8) ReadError![]u8 {
    const fd = try openRead(path);
    defer _ = linux.close(fd);
    var n: usize = 0;
    while (n < buf.len) {
        const got = try readSome(fd, buf[n..]);
        if (got == 0) break;
        n += got;
    }
    return buf[0..n];
}

/// Read the whole file into memory owned by `gpa`.
pub fn readFileAlloc(gpa: Allocator, path: [*:0]const u8, max_bytes: usize) (ReadError || error{FileTooBig})![]u8 {
    const fd = try openRead(path);
    defer _ = linux.close(fd);
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(gpa);
    while (true) {
        try list.ensureUnusedCapacity(gpa, 4096);
        const got = try readSome(fd, list.unusedCapacitySlice());
        if (got == 0) break;
        list.items.len += got;
        if (list.items.len > max_bytes) return error.FileTooBig;
    }
    return list.toOwnedSlice(gpa);
}

/// Write all of `bytes` to `fd` (stdout/stderr), ignoring errors.
pub fn writeAllFd(fd: linux.fd_t, bytes: []const u8) void {
    var rest = bytes;
    while (rest.len > 0) {
        const rc = linux.write(fd, rest.ptr, rest.len);
        switch (linux.errno(rc)) {
            .SUCCESS => rest = rest[rc..],
            .INTR => continue,
            else => return,
        }
    }
}

test "readFileBuf and readFileAlloc read a real file" {
    // /proc/self/cmdline always exists on Linux and isn't empty.
    var buf: [16]u8 = undefined;
    const head = try readFileBuf("/proc/self/cmdline", &buf);
    try std.testing.expect(head.len > 0);

    const all = try readFileAlloc(std.testing.allocator, "/proc/self/cmdline", 1 << 20);
    defer std.testing.allocator.free(all);
    try std.testing.expect(std.mem.startsWith(u8, all, head));

    try std.testing.expectError(error.FileNotFound, readFileBuf("/nonexistent/fibrewatch", &buf));
}
