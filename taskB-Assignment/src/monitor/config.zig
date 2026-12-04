//! Parses the targets file and command-line flags.
//!
//! Everything here is pure (no I/O), so it is all unit-tested below.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Scheme = enum {
    http,
    https,

    pub fn defaultPort(self: Scheme) u16 {
        return switch (self) {
            .http => 80,
            .https => 443,
        };
    }
};

pub const HttpTarget = struct {
    scheme: Scheme,
    host: []const u8,
    port: u16,
    path: []const u8,
};

pub const SystemdTarget = struct {
    /// Always ends in a unit suffix, e.g. "sshd.service".
    unit: []const u8,
    /// Which systemd manager: the system one (`systemd:`) or the user's own
    /// (`systemd-user:`, i.e. `systemctl --user`), which needs no root.
    scope: Scope = .system,

    pub const Scope = enum {
        system,
        user,

        /// The prefix used in targets files and labels.
        pub fn prefix(self: Scope) []const u8 {
            return switch (self) {
                .system => "systemd:",
                .user => "systemd-user:",
            };
        }
    };
};

pub const Target = union(enum) {
    http: HttpTarget,
    systemd: SystemdTarget,

    /// Text shown on the status page, e.g. "https://github.com/" or "systemd:sshd.service".
    /// The port is only shown when it isn't the scheme's default.
    /// Truncated (never an error) if `buf` is too small.
    pub fn label(self: Target, buf: []u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        switch (self) {
            .http => |h| {
                w.print("{t}://{s}", .{ h.scheme, h.host }) catch {};
                if (h.port != h.scheme.defaultPort()) w.print(":{d}", .{h.port}) catch {};
                w.writeAll(h.path) catch {};
            },
            .systemd => |s| w.print("{s}{s}", .{ s.scope.prefix(), s.unit }) catch {},
        }
        return w.buffered();
    }
};

/// The status page's history bar can't be longer than the ring in state.zig.
pub const max_history = 90;

pub const Options = struct {
    targets_path: []const u8 = "examples/targets.txt",
    interval_s: u32 = 30,
    timeout_s: u32 = 10,
    port: u16 = 8080,
    /// Samples shown in the bar, 1..max_history.
    history: u16 = max_history,
    /// Run every check once, print the results and exit (no web server).
    once: bool = false,
    /// Skip TLS certificate verification.
    insecure: bool = false,
};

pub const usage =
    \\usage: uptime [options]
    \\
    \\  --targets PATH    targets file (default examples/targets.txt)
    \\  --interval SECS   seconds between checks of one target (default 30)
    \\  --timeout SECS    per-check timeout (default 10)
    \\  --port PORT       status page port (default 8080)
    \\  --history N       samples shown per target, 1-90 (default 90)
    \\  --once            check every target once, print a table and exit
    \\  --insecure        don't verify TLS certificates
    \\  --help            show this help
    \\
    \\Flags also accept --flag=value.
    \\
;

/// Where a parse error happened, for the error message in main.
pub const Diagnostic = struct {
    /// 1-based line number in the targets file (0 for command-line errors).
    line: usize = 0,
    /// The offending line or argument.
    text: []const u8 = "",
};

pub const ParseError = error{ InvalidTarget, InvalidPort, EmptyHost } || Allocator.Error;

/// Unit types systemd knows about; anything else gets ".service" appended.
const unit_suffixes = [_][]const u8{
    ".service", ".socket", ".timer", ".target", ".mount", ".automount",
    ".path",    ".slice",  ".scope", ".device", ".swap",
};

/// Drop an inline "# comment" and surrounding whitespace.
fn stripComment(line: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, line, '#') orelse line.len;
    return std.mem.trim(u8, line[0..end], " \t\r");
}

fn isHostChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '.' or ch == '_';
}

/// Parse one line.
///   "github.com"                -> https, port 443, path "/"
///   "http://host:8080/health"  -> as written
///   "systemd:sshd"             -> unit "sshd.service"
///   "systemd-user:demo"        -> unit "demo.service" of the user's own manager
/// Inline "#" comments and surrounding whitespace are ignored. A line that is
/// empty after that is an error here (parseFile skips them before calling).
/// Strings in the result point into `line` unless a suffix had to be added (then `arena`).
pub fn parseLine(arena: Allocator, line: []const u8) ParseError!Target {
    const text = stripComment(line);
    if (text.len == 0) return error.InvalidTarget;
    // Targets never contain whitespace, so "github.com extra" is a typo.
    if (std.mem.indexOfAny(u8, text, " \t") != null) return error.InvalidTarget;

    inline for (.{ SystemdTarget.Scope.system, SystemdTarget.Scope.user }) |scope| {
        if (std.mem.startsWith(u8, text, scope.prefix())) return parseUnit(arena, text[scope.prefix().len..], scope);
    }

    var scheme: Scheme = .https;
    var rest = text;
    if (std.mem.indexOf(u8, text, "://")) |i| {
        scheme = std.meta.stringToEnum(Scheme, text[0..i]) orelse return error.InvalidTarget;
        rest = text[i + 3 ..];
    }

    // rest = authority [path]
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const authority = rest[0..slash];
    const path = if (slash < rest.len) rest[slash..] else "/";

    var host = authority;
    var port = scheme.defaultPort();
    if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon| {
        host = authority[0..colon];
        port = std.fmt.parseInt(u16, authority[colon + 1 ..], 10) catch return error.InvalidPort;
        if (port == 0) return error.InvalidPort;
    }
    if (host.len == 0) return error.EmptyHost;
    // No userinfo ("user@host") or IPv6 literals ("[::1]"): keeps the DNS client simple.
    for (host) |ch| if (!isHostChar(ch)) return error.InvalidTarget;

    return .{ .http = .{ .scheme = scheme, .host = host, .port = port, .path = path } };
}

/// "sshd" -> "sshd.service"; a name that already has a unit suffix is kept.
fn parseUnit(arena: Allocator, unit: []const u8, scope: SystemdTarget.Scope) ParseError!Target {
    if (unit.len == 0 or std.mem.indexOfScalar(u8, unit, '/') != null) return error.InvalidTarget;
    for (unit_suffixes) |suffix| {
        if (std.mem.endsWith(u8, unit, suffix)) return .{ .systemd = .{ .unit = unit, .scope = scope } };
    }
    return .{ .systemd = .{ .unit = try std.fmt.allocPrint(arena, "{s}.service", .{unit}), .scope = scope } };
}

/// Parse the whole file contents: skip blank lines and comments.
/// On error, `diag` (if given) says which line was wrong.
pub fn parseFile(arena: Allocator, contents: []const u8, diag: ?*Diagnostic) ParseError![]Target {
    var list: std.ArrayList(Target) = .empty;
    var lines = std.mem.splitScalar(u8, contents, '\n');
    var line_no: usize = 0;
    while (lines.next()) |line| {
        line_no += 1;
        if (stripComment(line).len == 0) continue;
        const t = parseLine(arena, line) catch |err| {
            if (diag) |d| d.* = .{ .line = line_no, .text = std.mem.trim(u8, line, " \t\r") };
            return err;
        };
        try list.append(arena, t);
    }
    return list.toOwnedSlice(arena);
}

pub const ArgsError = error{ HelpRequested, UnknownFlag, MissingValue, InvalidValue };

/// Parse argv (after the program name). Flags: --targets, --interval,
/// --timeout, --port, --history, --once, --insecure, --help.
/// Values can be given as "--port 9000" or "--port=9000".
/// --help returns error.HelpRequested so the caller decides where usage goes.
pub fn parseArgs(args: []const []const u8, diag: ?*Diagnostic) ArgsError!Options {
    var o: Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (diag) |d| d.* = .{ .text = arg };

        // Split "--flag=value".
        var flag = arg;
        var inline_value: ?[]const u8 = null;
        if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
            flag = arg[0..eq];
            inline_value = arg[eq + 1 ..];
        }

        const Flag = enum { @"--targets", @"--interval", @"--timeout", @"--port", @"--history", @"--once", @"--insecure", @"--help", @"-h" };
        const f = std.meta.stringToEnum(Flag, flag) orelse return error.UnknownFlag;

        switch (f) {
            .@"--help", .@"-h" => return error.HelpRequested,
            .@"--once", .@"--insecure" => {
                if (inline_value != null) return error.InvalidValue;
                if (f == .@"--once") o.once = true else o.insecure = true;
                continue;
            },
            else => {},
        }

        const value = inline_value orelse blk: {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            break :blk args[i];
        };
        switch (f) {
            .@"--targets" => {
                if (value.len == 0) return error.InvalidValue;
                o.targets_path = value;
            },
            .@"--interval" => o.interval_s = try positive(u32, value),
            .@"--timeout" => o.timeout_s = try positive(u32, value),
            .@"--port" => o.port = try positive(u16, value),
            .@"--history" => {
                o.history = try positive(u16, value);
                if (o.history > max_history) return error.InvalidValue;
            },
            else => unreachable,
        }
    }
    if (diag) |d| d.* = .{};
    return o;
}

fn positive(comptime T: type, s: []const u8) error{InvalidValue}!T {
    const v = std.fmt.parseInt(T, s, 10) catch return error.InvalidValue;
    if (v == 0) return error.InvalidValue;
    return v;
}

const testing = std.testing;
const implemented = true;

test "bare host defaults to https on 443" {
    if (!implemented) return error.SkipZigTest;
    const t = try parseLine(testing.allocator, "github.com");
    try testing.expectEqual(Scheme.https, t.http.scheme);
    try testing.expectEqual(@as(u16, 443), t.http.port);
    try testing.expectEqualStrings("/", t.http.path);
}

test "explicit url with port and path" {
    if (!implemented) return error.SkipZigTest;
    const t = try parseLine(testing.allocator, "http://example.org:8080/health");
    try testing.expectEqual(Scheme.http, t.http.scheme);
    try testing.expectEqualStrings("example.org", t.http.host);
    try testing.expectEqual(@as(u16, 8080), t.http.port);
    try testing.expectEqualStrings("/health", t.http.path);
}

test "http scheme defaults to port 80" {
    const t = try parseLine(testing.allocator, "http://example.org");
    try testing.expectEqual(@as(u16, 80), t.http.port);
    try testing.expectEqualStrings("/", t.http.path);
}

test "systemd unit gets .service suffix" {
    if (!implemented) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try parseLine(arena.allocator(), "systemd:sshd");
    try testing.expectEqualStrings("sshd.service", t.systemd.unit);
}

test "systemd unit with a suffix is kept as written" {
    const t = try parseLine(testing.allocator, "systemd:docker.socket");
    try testing.expectEqualStrings("docker.socket", t.systemd.unit);
}

test "inline comment and whitespace are ignored" {
    const t = try parseLine(testing.allocator, "  github.com   # main site\r");
    try testing.expectEqualStrings("github.com", t.http.host);
}

test "IPv4 literal host" {
    const t = try parseLine(testing.allocator, "http://192.168.1.1:8080/");
    try testing.expectEqualStrings("192.168.1.1", t.http.host);
    try testing.expectEqual(@as(u16, 8080), t.http.port);
}

test "bad lines are rejected" {
    const a = testing.allocator;
    try testing.expectError(error.InvalidPort, parseLine(a, "http://host:99999/"));
    try testing.expectError(error.InvalidPort, parseLine(a, "http://host:abc/"));
    try testing.expectError(error.InvalidPort, parseLine(a, "host:0"));
    try testing.expectError(error.InvalidPort, parseLine(a, "host:"));
    try testing.expectError(error.EmptyHost, parseLine(a, "https://"));
    try testing.expectError(error.EmptyHost, parseLine(a, "https://:8080/x"));
    try testing.expectError(error.InvalidTarget, parseLine(a, "ftp://example.org"));
    try testing.expectError(error.InvalidTarget, parseLine(a, "systemd:"));
    try testing.expectError(error.InvalidTarget, parseLine(a, "user@host"));
    try testing.expectError(error.InvalidTarget, parseLine(a, "github.com extra"));
    try testing.expectError(error.InvalidTarget, parseLine(a, "# only a comment"));
}

test "parseFile skips blanks and comments and reports the bad line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const targets = try parseFile(a,
        \\# header
        \\
        \\github.com
        \\   # indented comment
        \\systemd:sshd   # inline
        \\
    , null);
    try testing.expectEqual(@as(usize, 2), targets.len);
    try testing.expectEqualStrings("github.com", targets[0].http.host);
    try testing.expectEqualStrings("sshd.service", targets[1].systemd.unit);

    var diag: Diagnostic = .{};
    try testing.expectError(error.InvalidPort, parseFile(a, "github.com\nhost:x\n", &diag));
    try testing.expectEqual(@as(usize, 2), diag.line);
    try testing.expectEqualStrings("host:x", diag.text);
}

test "label shows non-default ports only" {
    var buf: [64]u8 = undefined;
    const a = testing.allocator;
    try testing.expectEqualStrings("https://github.com/", (try parseLine(a, "github.com")).label(&buf));
    try testing.expectEqualStrings("http://example.org:8080/health", (try parseLine(a, "http://example.org:8080/health")).label(&buf));
    try testing.expectEqualStrings("http://example.org/", (try parseLine(a, "http://example.org:80")).label(&buf));
    try testing.expectEqualStrings("systemd:docker.socket", (try parseLine(a, "systemd:docker.socket")).label(&buf));

    var tiny: [5]u8 = undefined;
    try testing.expectEqualStrings("https", (try parseLine(a, "github.com")).label(&tiny));
}

test "parseArgs" {
    const o = try parseArgs(&.{ "--targets", "t.txt", "--interval=5", "--port", "9000", "--once", "--history", "30" }, null);
    try testing.expectEqualStrings("t.txt", o.targets_path);
    try testing.expectEqual(@as(u32, 5), o.interval_s);
    try testing.expectEqual(@as(u16, 9000), o.port);
    try testing.expectEqual(@as(u16, 30), o.history);
    try testing.expect(o.once);
    try testing.expect(!o.insecure);
    try testing.expectEqual(@as(u32, 10), o.timeout_s);

    var diag: Diagnostic = .{};
    try testing.expectError(error.UnknownFlag, parseArgs(&.{ "--once", "--bogus" }, &diag));
    try testing.expectEqualStrings("--bogus", diag.text);
    try testing.expectError(error.HelpRequested, parseArgs(&.{"--help"}, null));
    try testing.expectError(error.MissingValue, parseArgs(&.{"--port"}, null));
    try testing.expectError(error.InvalidValue, parseArgs(&.{ "--port", "0" }, null));
    try testing.expectError(error.InvalidValue, parseArgs(&.{"--interval=abc"}, null));
    try testing.expectError(error.InvalidValue, parseArgs(&.{"--history=91"}, null));
    try testing.expectError(error.InvalidValue, parseArgs(&.{"--once=yes"}, null));
}

test "systemd-user targets use the user's manager" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try parseLine(arena.allocator(), "systemd-user:fibrewatch-demo");
    try testing.expectEqualStrings("fibrewatch-demo.service", t.systemd.unit);
    try testing.expectEqual(SystemdTarget.Scope.user, t.systemd.scope);
    try testing.expectEqual(SystemdTarget.Scope.system, (try parseLine(arena.allocator(), "systemd:sshd")).systemd.scope);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("systemd-user:fibrewatch-demo.service", t.label(&buf));
    try testing.expectError(error.InvalidTarget, parseLine(arena.allocator(), "systemd-user:"));
}
